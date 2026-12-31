// Draws frames on Metal. The planes of each decoded frame are copied into textures, and the shader
// turns them into RGB.
#include "video_node.h"

#import <Metal/Metal.h>

#include <gst/video/video.h>

#include <QtGui/QImage>
#include <QtGui/QMatrix4x4>
#include <QtQuick/QQuickWindow>
#include <QtQuick/QSGRendererInterface>

#include <cstdio>
#include <cstring>
#include <mutex>
#include <utility>

namespace {

// The one window of the app, set before it is shown and read on the render thread.
QQuickWindow *g_window = nullptr;

NSString *const kShader = @R"(
#include <metal_stdlib>
using namespace metal;

struct Constants {
    float4x4 mvp;
    float4 part;
    float2 size;
    float gamma;
    float fullRange;
    packed_float3 luma;
};
struct V { float4 p [[position]]; float2 t; };

vertex V vs(uint id [[vertex_id]], constant Constants &c [[buffer(0)]]) {
    float2 corner = float2(id & 1, id >> 1);
    V o;
    o.t = c.part.xy + corner * c.part.zw;
    o.p = c.mvp * float4(corner * c.size, 0, 1);
    return o;
}

fragment float4 ps(V i [[stage_in]], constant Constants &c [[buffer(0)]],
                   texture2d<float> y [[texture(0)]], texture2d<float> uv [[texture(1)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float Y = y.sample(s, i.t).r;
    float2 chroma = uv.sample(s, i.t).rg - 0.5;
    if (c.fullRange < 0.5) {
        Y = (Y - 16.0 / 255.0) * 255.0 / 219.0;
        chroma *= 255.0 / 224.0;
    }
    float3 luma = c.luma;
    float r = Y + 2 * (1 - luma.r) * chroma.y;
    float b = Y + 2 * (1 - luma.b) * chroma.x;
    float g = (Y - luma.r * r - luma.b * b) / luma.g;
    float3 color = saturate(float3(r, g, b));
    return float4(c.gamma == 1 ? color : pow(color, float3(1 / c.gamma)), 1);
}
)";

// Laid out as the struct of the shader, where a float4x4 aligns the whole to 16 bytes.
struct Constants {
    float mvp[16];
    float part[4];
    float size[2];
    float gamma;
    float fullRange;
    float luma[3];
    float padding;
};
static_assert(sizeof(Constants) == 112, "has to match the shader");

// Shared by all items, which draw on the same thread and device.
struct Pipeline {
    id<MTLDevice> device;
    id<MTLRenderPipelineState> screen;
    id<MTLRenderPipelineState> photo;
    id<MTLDepthStencilState> noDepth;
    id<MTLCommandQueue> photoQueue;
};

Pipeline &pipeline(id<MTLDevice> device) {
    static Pipeline p;
    if (p.device == device) return p;
    p = Pipeline{};
    p.device = device;
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:kShader options:nil error:&error];
    if (!library) {
        fprintf(stderr, "shader error (%s)\n", error.localizedDescription.UTF8String);
        return p;
    }
    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = [library newFunctionWithName:@"vs"];
    desc.fragmentFunction = [library newFunctionWithName:@"ps"];
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    p.photo = [device newRenderPipelineStateWithDescriptor:desc error:&error];
    // What the window of Qt renders to, with the depth format Qt picks for the device.
    // Intel Macs may still take the older one, which the SDK of macOS 27 marks as deprecated.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    const MTLPixelFormat depth = device.isDepth24Stencil8PixelFormatSupported ? MTLPixelFormatDepth24Unorm_Stencil8
                                                                              : MTLPixelFormatDepth32Float_Stencil8;
#pragma clang diagnostic pop
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    desc.depthAttachmentPixelFormat = depth;
    desc.stencilAttachmentPixelFormat = depth;
    p.screen = [device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (!p.screen || !p.photo) fprintf(stderr, "pipeline error (%s)\n", error.localizedDescription.UTF8String);
    p.noDepth = [device newDepthStencilStateWithDescriptor:[MTLDepthStencilDescriptor new]];
    p.photoQueue = [device newCommandQueue];
    return p;
}

// The GPU may still be reading the frames before, so a new one is written to another set.
constexpr int kSets = 3;

struct Planes {
    id<MTLTexture> y;
    id<MTLTexture> uv;
};

} // namespace

// Owned by both the item and its node. The textures are only touched on the render thread, and the
// frames are also let go from the interface thread while the window isn't rendered, under `frames`.
struct MetalResources : VideoResources {
    std::mutex frames;
    RigelFrame next{};
    Planes sets[kSets];
    int set = 0;
    bool filled = false;
    int width = 0, height = 0, fullRange = 0, matrix = 0;

    void releaseFrames() override {
        std::lock_guard lock(frames);
        release(next);
    }

    void clear() override {
        for (Planes &planes : sets) planes = Planes{};
        filled = false;
        releaseFrames();
    }
};

namespace {

class VideoNode : public VideoNodeBase {
public:
    VideoNode(std::shared_ptr<MetalResources> resources, std::shared_ptr<ItemLink> link)
        : m_res(std::move(resources)), m_link(std::move(link)) {}
    ~VideoNode() override { m_res->clear(); }

    void setFrame(const RigelFrame &frame, const QRectF &rect, const QRectF &view, float gamma) override {
        m_rect = rect;
        m_view = view;
        m_gamma = gamma;
        if (frame.release) {
            std::lock_guard lock(m_res->frames);
            release(m_res->next);
            m_res->next = frame;
        }
    }

    void requestPhoto(const QString &name) override { m_photoName = name; }

    StateFlags changedStates() const override { return BlendState | DepthState | ScissorState | ViewportState; }
    RenderingFlags flags() const override { return BoundedRectRendering | OpaqueRendering; }
    QRectF rect() const override { return m_rect; }

    void releaseResources() override { m_res->clear(); }

    // The copy ends the life of the frame, which goes back to the decoder right after it.
    void prepare() override {
        std::lock_guard lock(m_res->frames);
        if (!m_res->next.release) return;
        upload(m_res->next);
        release(m_res->next);
    }

    void render(const RenderState *state) override {
        id<MTLRenderCommandEncoder> encoder = nil;
        id<MTLDevice> device = nil;
        if (g_window) {
            QSGRendererInterface *renderer = g_window->rendererInterface();
            encoder = (__bridge id<MTLRenderCommandEncoder>)renderer->getResource(
                g_window, QSGRendererInterface::CommandEncoderResource);
            device = (__bridge id<MTLDevice>)renderer->getResource(g_window, QSGRendererInterface::DeviceResource);
        }
        if (!encoder || !device || !m_res->filled) {
            if (!m_photoName.isEmpty()) {
                m_photoName.clear();
                m_link->report({});
            }
            return;
        }
        Pipeline &p = pipeline(device);
        if (!p.screen || !p.photo) {
            m_picture.failed(*m_link);
            return;
        }
        if (!m_photoName.isEmpty()) takePhoto(p);

        const QSize target = g_window->size() * g_window->effectiveDevicePixelRatio();
        [encoder setViewport:MTLViewport{0, 0, double(target.width()), double(target.height()), 0, 1}];
        QRect clip(QPoint(0, 0), target);
        if (state->scissorEnabled()) {
            // The scene graph counts from the bottom of the target.
            const QRect scissor = state->scissorRect();
            clip &= QRect(scissor.x(), target.height() - scissor.y() - scissor.height(), scissor.width(),
                          scissor.height());
        }
        if (clip.isEmpty()) return;
        [encoder setScissorRect:MTLScissorRect{NSUInteger(clip.x()), NSUInteger(clip.y()), NSUInteger(clip.width()),
                                               NSUInteger(clip.height())}];

        QMatrix4x4 mvp = *state->projectionMatrix() * *matrix();
        mvp.translate(float(m_rect.x()), float(m_rect.y()));
        [encoder setRenderPipelineState:p.screen];
        [encoder setDepthStencilState:p.noDepth];
        [encoder setCullMode:MTLCullModeNone];
        draw(encoder, mvp, float(m_rect.width()), float(m_rect.height()));
    }

private:
    void upload(const RigelFrame &frame) {
        id<MTLDevice> device = g_window ? (__bridge id<MTLDevice>)g_window->rendererInterface()->getResource(
                                              g_window, QSGRendererInterface::DeviceResource)
                                        : nil;
        if (!device) return;
        GstSample *sample = static_cast<GstSample *>(frame.sample);
        GstBuffer *buffer = gst_sample_get_buffer(sample);
        GstCaps *caps = gst_sample_get_caps(sample);
        GstVideoInfo info;
        GstVideoFrame mapped;
        // Without this the tile would stay black while the stream counts as playing.
        if (!buffer || !caps || !gst_video_info_from_caps(&info, caps) ||
            !gst_video_frame_map(&mapped, &info, buffer, GST_MAP_READ)) {
            if (m_picture.failed(*m_link)) fprintf(stderr, "a frame of the decoder couldn't be read\n");
            return;
        }
        // P010 keeps 10 bits at the top of 16, which read as unsigned normalized come out in the
        // same range as NV12, so the shader is the same.
        const bool deep = GST_VIDEO_FRAME_FORMAT(&mapped) == GST_VIDEO_FORMAT_P010_10LE;
        const int set = (m_res->set + 1) % kSets;
        Planes &planes = m_res->sets[set];
        const bool copied =
            copy(device, planes.y, mapped, 0, deep ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm) &&
            copy(device, planes.uv, mapped, 1, deep ? MTLPixelFormatRG16Unorm : MTLPixelFormatRG8Unorm);
        gst_video_frame_unmap(&mapped);
        if (!copied) {
            if (m_picture.failed(*m_link)) fprintf(stderr, "could not create a video texture\n");
            return;
        }
        m_res->set = set;
        m_res->filled = true;
        m_res->width = frame.width;
        m_res->height = frame.height;
        m_res->fullRange = frame.full_range;
        m_res->matrix = frame.matrix;
        m_picture.shown(*m_link);
    }

    static bool copy(id<MTLDevice> device, id<MTLTexture> __strong &texture, const GstVideoFrame &frame, int plane,
                     MTLPixelFormat format) {
        // The second plane holds both chroma components, so its size is the one of either.
        const NSUInteger width = NSUInteger(GST_VIDEO_FRAME_COMP_WIDTH(&frame, plane));
        const NSUInteger height = NSUInteger(GST_VIDEO_FRAME_COMP_HEIGHT(&frame, plane));
        if (!texture || texture.width != width || texture.height != height || texture.pixelFormat != format) {
            MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                                            width:width
                                                                                           height:height
                                                                                        mipmapped:NO];
            desc.usage = MTLTextureUsageShaderRead;
            texture = [device newTextureWithDescriptor:desc];
        }
        if (!texture) return false;
        [texture replaceRegion:MTLRegionMake2D(0, 0, width, height)
                   mipmapLevel:0
                     withBytes:GST_VIDEO_FRAME_PLANE_DATA(&frame, plane)
                   bytesPerRow:NSUInteger(GST_VIDEO_FRAME_PLANE_STRIDE(&frame, plane))];
        return true;
    }

    void draw(id<MTLRenderCommandEncoder> encoder, const QMatrix4x4 &mvp, float width, float height) {
        Constants c{};
        std::memcpy(c.mvp, mvp.constData(), sizeof c.mvp);
        c.part[0] = float(m_view.left());
        c.part[1] = float(m_view.top());
        c.part[2] = float(m_view.width());
        c.part[3] = float(m_view.height());
        c.size[0] = width;
        c.size[1] = height;
        c.gamma = m_gamma;
        c.fullRange = float(m_res->fullRange);
        // Weights of red, green and blue, which define BT.601, BT.709 and BT.2020.
        const float weights[3][3] = {{0.299f, 0.587f, 0.114f}, {0.2126f, 0.7152f, 0.0722f}, {0.2627f, 0.678f, 0.0593f}};
        std::memcpy(c.luma, weights[qBound(0, m_res->matrix, 2)], sizeof c.luma);
        [encoder setVertexBytes:&c length:sizeof c atIndex:0];
        [encoder setFragmentBytes:&c length:sizeof c atIndex:0];
        [encoder setFragmentTexture:m_res->sets[m_res->set].y atIndex:0];
        [encoder setFragmentTexture:m_res->sets[m_res->set].uv atIndex:1];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    }

    // Draws the frame at the size of the video, since the item is usually smaller, with the same
    // shader as the screen so the photo gets the same colors. It waits for the GPU, on a queue of
    // its own, so the pass of the window is left alone.
    void takePhoto(Pipeline &p) {
        const QString name = std::exchange(m_photoName, QString());
        const int width = qMax(1, qRound(m_res->width * m_view.width()));
        const int height = qMax(1, qRound(m_res->height * m_view.height()));
        MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                        width:NSUInteger(width)
                                                                                       height:NSUInteger(height)
                                                                                    mipmapped:NO];
        desc.usage = MTLTextureUsageRenderTarget;
        id<MTLTexture> target = [p.device newTextureWithDescriptor:desc];
        QImage image(width, height, QImage::Format_RGBX8888);
        if (!target || image.isNull()) {
            m_link->report({});
            return;
        }
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor new];
        pass.colorAttachments[0].texture = target;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLCommandBuffer> commands = [p.photoQueue commandBuffer];
        id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
        [encoder setRenderPipelineState:p.photo];
        // From the top left of the picture, in the clip space of Metal.
        QMatrix4x4 mvp;
        mvp.translate(-1, 1);
        mvp.scale(2.0f / float(width), -2.0f / float(height));
        draw(encoder, mvp, float(width), float(height));
        [encoder endEncoding];
        [commands commit];
        [commands waitUntilCompleted];
        if (commands.status != MTLCommandBufferStatusCompleted) {
            m_link->report({});
            return;
        }
        [target getBytes:image.bits()
             bytesPerRow:NSUInteger(image.bytesPerLine())
              fromRegion:MTLRegionMake2D(0, 0, NSUInteger(width), NSUInteger(height))
             mipmapLevel:0];
        savePhotoImage(image, name, m_link);
    }

    std::shared_ptr<MetalResources> m_res;
    std::shared_ptr<ItemLink> m_link;
    QString m_photoName;
    QRectF m_rect;
    QRectF m_view{0, 0, 1, 1};
    float m_gamma = 1;
    PictureReport m_picture;
};

} // namespace

std::shared_ptr<VideoResources> createVideoResources() { return std::make_shared<MetalResources>(); }

VideoNodeBase *createVideoNode(std::shared_ptr<VideoResources> resources, std::shared_ptr<ItemLink> link) {
    return new VideoNode(std::static_pointer_cast<MetalResources>(std::move(resources)), std::move(link));
}

void prepareGraphics() {}

void prepareWindow(QQuickWindow *window) {
    g_window = window;
    QObject::connect(window, &QObject::destroyed, [] { g_window = nullptr; });
}

bool hasSuperResolution() { return false; }
bool hasRtxHdr() { return false; }
QSGNode *createHdrPassNode() { return nullptr; }

extern "C" bool rigel_graphics_ready() { return true; }
