package opensource.jmtt2mic;

import android.graphics.PixelFormat;
import android.hardware.HardwareBuffer;
import android.media.Image;
import android.media.ImageReader;
import android.media.ImageWriter;
import android.hardware.SyncFence;
import android.os.Handler;
import android.os.Looper;
import java.io.IOException;
import java.time.Duration;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import android.os.Build;
import android.view.Surface;

import androidx.annotation.Keep;
import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.view.TextureRegistry;

import java.util.HashMap;

// One producer buffer per immutable reader page. Never send pixel bytes over
// the method channel. The producer keeps its own ref while a worker is active.
@Keep
public final class PageTextures implements MethodChannel.MethodCallHandler {
    private static native boolean bind(long job, Surface surface);
    private final HashMap<Long, Slot> pages = new HashMap<>();
    private final MethodChannel channel;
    private final TextureRegistry textures;
    private static native boolean bindGpu(long job, HardwareBuffer buffer);
    private final ExecutorService allocations = Executors.newSingleThreadExecutor();
    private final Handler main = new Handler(Looper.getMainLooper());
    private boolean disposed;
    private boolean loaded;

    public PageTextures(FlutterEngine engine) {
        textures = engine.getRenderer();
        channel = new MethodChannel(engine.getDartExecutor().getBinaryMessenger(), "jasmine/page_texture");
        channel.setMethodCallHandler(this);
    }

    private static final class Slot {
        final long job;
        final ImageReader reader;
        final TextureRegistry.ImageTextureEntry entry;
        boolean published;
        ImageWriter writer;
        Image output;
        long bufferId;

        Slot(long id, ImageReader r, TextureRegistry.ImageTextureEntry e) {
            job = id;
            reader = r;
            entry = e;
        }

        // Allocate outside the platform thread. A new writer owns exactly
        // one image. Never hand Vulkan a buffer with an unsignalled fence.
        boolean prepareGpu() {
            if (Build.VERSION.SDK_INT < 33) return false;
            try {
                writer = new ImageWriter.Builder(reader.getSurface())
                        .setMaxImages(1)
                        .setHardwareBufferFormat(HardwareBuffer.RGBA_8888)
                        .setWidthAndHeight(reader.getWidth(), reader.getHeight())
                        .setUsage(HardwareBuffer.USAGE_GPU_DATA_BUFFER
                                | HardwareBuffer.USAGE_GPU_SAMPLED_IMAGE)
                        .build();
                output = writer.dequeueInputImage();
                try (SyncFence fence = output.getFence()) {
                    if (fence.isValid() && !fence.await(Duration.ofMillis(80))) return false;
                }
                try (HardwareBuffer buffer = output.getHardwareBuffer()) {
                    if (buffer == null) return false;
                    bufferId = buffer.getId();
                    return bindGpu(job, buffer);
                }
            } catch (RuntimeException | LinkageError | IOException | OutOfMemoryError ignored) {
                return false;
            }
        }

        boolean publish() {
            if (published) return true;
            if (Build.VERSION.SDK_INT < 29) return false;
            if (writer != null && output != null) {
                writer.queueInputImage(output);
                output = null;
            }
            Image image = reader.acquireNextImage();
            if (image == null) return false;
            try {
                if (image.getWidth() != reader.getWidth() || image.getHeight() != reader.getHeight()) {
                    return false;
                }
                if (writer != null && Build.VERSION.SDK_INT >= 33) {
                    try (HardwareBuffer frame = image.getHardwareBuffer()) {
                        if (frame == null || frame.getId() != bufferId) return false;
                    }
                }
                entry.pushImage(image);
                published = true;
                return true;
            } finally {
                if (!published) image.close();
            }
        }

        void releaseProducer() {
            if (writer != null) {
                bindGpu(job, null);
                if (output != null) output.close();
                output = null;
                writer.close();
                writer = null;
            } else {
                bind(job, null);
            }
        }

        void close() {
            try {
                releaseProducer();
            } finally {
                try { entry.release(); } finally { reader.close(); }
            }
        }
    }

    private void prepare(long job, int width, int height, MethodChannel.Result result) {
        if (Build.VERSION.SDK_INT < 33 || !"SM8650".equals(Build.SOC_MODEL)
                || pages.size() >= 10 || pages.containsKey(job)
                || width < 512 || height < 512 || width > 16384 || height > 16384
                || (long) width * height * 4 > (160L << 20) || disposed) {
            result.success(null);
            return;
        }
        if (!loaded) {
            System.loadLibrary("jasmine_sr");
            loaded = true;
        }
        ImageReader reader = ImageReader.newInstance(width, height, PixelFormat.RGBA_8888, 2,
                HardwareBuffer.USAGE_GPU_SAMPLED_IMAGE);
        final Slot slot;
        try {
            slot = new Slot(job, reader, textures.createImageTexture());
        } catch (RuntimeException | LinkageError | OutOfMemoryError e) {
            reader.close();
            throw e;
        }
        allocations.execute(() -> {
            boolean ok = slot.prepareGpu();
            if (!ok) {
                try {
                    slot.releaseProducer();
                    ok = bind(job, reader.getSurface());
                } catch (RuntimeException | LinkageError ignored) {
                    ok = false;
                }
            }
            final boolean bound = ok;
            main.post(() -> {
                if (disposed || !bound || pages.size() >= 10 || pages.containsKey(job)) {
                    slot.close();
                    result.success(null);
                    return;
                }
                pages.put(job, slot);
                result.success(slot.entry.id());
            });
        });
    }

    @Override
    public void onMethodCall(MethodCall call, MethodChannel.Result result) {
        Object value = null;
        try {
            Number number = call.argument("job");
            long job = number.longValue();
            switch (call.method) {
                case "prepare":
                    prepare(job, call.argument("width"), call.argument("height"), result);
                    return;
                case "publish":
                    Slot slot = pages.get(job);
                    value = slot != null && slot.publish();
                    break;
                case "release":
                    Slot old = pages.remove(job);
                    if (old != null) old.close();
                    break;
                default:
                    result.notImplemented();
                    return;
            }
        } catch (RuntimeException | LinkageError | OutOfMemoryError ignored) {
            // The Dart caller retains the original and the ordinary RGBA path.
        }
        result.success(value);
    }

    public void dispose() {
        disposed = true;
        allocations.shutdown();
        channel.setMethodCallHandler(null);
        for (Slot page : pages.values()) page.close();
        pages.clear();
    }
}
