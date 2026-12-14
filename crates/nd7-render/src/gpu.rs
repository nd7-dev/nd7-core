//! `wgpu` GPU renderer (Metal on macOS `CAMetalLayer`, Vulkan on Linux, plus headless offscreen).
//!
//! Renders a [`Scene`] in a single render pass with two instanced draw calls:
//! 1. Colored rectangles (`RectInstance`): backgrounds, selection, decorations, cursor.
//! 2. Textured glyphs (`GlyphInstance`): monochrome `R8Unorm` mask + `Rgba8UnormSrgb` color emoji.

use bytemuck::{Pod, Zeroable};

use crate::atlas::{GlyphAtlas, TextureAtlas};
use crate::scene::{GlyphInstance, RectInstance, Scene};

#[repr(C)]
#[derive(Debug, Clone, Copy, Pod, Zeroable)]
struct GlobalsUniform {
    viewport_size: [f32; 2],
    _pad: [f32; 2],
}

enum GpuTarget {
    #[cfg(target_os = "macos")]
    Surface {
        surface: wgpu::Surface<'static>,
        config: wgpu::SurfaceConfiguration,
    },
    Offscreen {
        texture: wgpu::Texture,
        view: wgpu::TextureView,
        width: u32,
        height: u32,
    },
}

struct GpuAtlasTexture {
    texture: wgpu::Texture,
    view: wgpu::TextureView,
    generation: u64,
    format: wgpu::TextureFormat,
}

impl GpuAtlasTexture {
    fn create(device: &wgpu::Device, label: &str, size: u32, format: wgpu::TextureFormat) -> Self {
        let texture = device.create_texture(&wgpu::TextureDescriptor {
            label: Some(label),
            size: wgpu::Extent3d {
                width: size,
                height: size,
                depth_or_array_layers: 1,
            },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format,
            usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_DST,
            view_formats: &[],
        });
        let view = texture.create_view(&wgpu::TextureViewDescriptor::default());
        Self {
            texture,
            view,
            generation: 0,
            format,
        }
    }

    /// Sync dirty rows from CPU `atlas` to GPU; returns `true` if texture was recreated.
    fn sync(
        &mut self,
        device: &wgpu::Device,
        queue: &wgpu::Queue,
        label: &str,
        atlas: &mut TextureAtlas,
    ) -> bool {
        let mut recreated = false;
        if self.generation != atlas.generation() {
            *self = Self::create(device, label, atlas.size(), self.format);
            self.generation = atlas.generation();
            recreated = true;
        }

        let bpp = atlas.bytes_per_pixel();
        let size = atlas.size();
        let row_bytes = size * bpp;

        if recreated {
            queue.write_texture(
                wgpu::TexelCopyTextureInfo {
                    texture: &self.texture,
                    mip_level: 0,
                    origin: wgpu::Origin3d::ZERO,
                    aspect: wgpu::TextureAspect::All,
                },
                atlas.pixels(),
                wgpu::TexelCopyBufferLayout {
                    offset: 0,
                    bytes_per_row: Some(row_bytes),
                    rows_per_image: Some(size),
                },
                wgpu::Extent3d {
                    width: size,
                    height: size,
                    depth_or_array_layers: 1,
                },
            );
            atlas.clear_dirty();
        } else if let Some((y_min, y_max)) = atlas.dirty_rows() {
            let rows = y_max - y_min;
            let start = (y_min * row_bytes) as usize;
            let end = (y_max * row_bytes) as usize;
            queue.write_texture(
                wgpu::TexelCopyTextureInfo {
                    texture: &self.texture,
                    mip_level: 0,
                    origin: wgpu::Origin3d {
                        x: 0,
                        y: y_min,
                        z: 0,
                    },
                    aspect: wgpu::TextureAspect::All,
                },
                &atlas.pixels()[start..end],
                wgpu::TexelCopyBufferLayout {
                    offset: 0,
                    bytes_per_row: Some(row_bytes),
                    rows_per_image: Some(rows),
                },
                wgpu::Extent3d {
                    width: size,
                    height: rows,
                    depth_or_array_layers: 1,
                },
            );
            atlas.clear_dirty();
        }

        recreated
    }
}

/// GPU timestamps taken at the render pass boundaries, for benchmarks only.
///
/// Off by default: only [`GpuRenderer::new_offscreen_timed`] creates this, so
/// the window and FFI paths record nothing and submit the same commands.
struct Timestamps {
    set: wgpu::QuerySet,
    resolve: wgpu::Buffer,
    readback: wgpu::Buffer,
    period_ns: f32,
}

/// Bytes two 64-bit timestamps occupy.
const TIMESTAMP_BYTES: u64 = 16;

impl Timestamps {
    fn new(device: &wgpu::Device, queue: &wgpu::Queue) -> Self {
        Self {
            set: device.create_query_set(&wgpu::QuerySetDescriptor {
                label: Some("nd7-frame-timestamps"),
                ty: wgpu::QueryType::Timestamp,
                count: 2,
            }),
            resolve: device.create_buffer(&wgpu::BufferDescriptor {
                label: Some("nd7-timestamp-resolve"),
                size: TIMESTAMP_BYTES,
                usage: wgpu::BufferUsages::QUERY_RESOLVE | wgpu::BufferUsages::COPY_SRC,
                mapped_at_creation: false,
            }),
            readback: device.create_buffer(&wgpu::BufferDescriptor {
                label: Some("nd7-timestamp-readback"),
                size: TIMESTAMP_BYTES,
                usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
                mapped_at_creation: false,
            }),
            period_ns: queue.get_timestamp_period(),
        }
    }
}

/// Instanced `wgpu` renderer targeting either a `CAMetalLayer` or an offscreen texture.
pub struct GpuRenderer {
    device: wgpu::Device,
    queue: wgpu::Queue,
    target: GpuTarget,
    format: wgpu::TextureFormat,
    globals_buf: wgpu::Buffer,
    globals_bind_group: wgpu::BindGroup,
    atlas_bind_group_layout: wgpu::BindGroupLayout,
    atlas_sampler: wgpu::Sampler,
    mask_tex: GpuAtlasTexture,
    color_tex: GpuAtlasTexture,
    atlas_bind_group: wgpu::BindGroup,
    rect_pipeline: wgpu::RenderPipeline,
    glyph_pipeline: wgpu::RenderPipeline,
    rect_buf: wgpu::Buffer,
    rect_cap: usize,
    glyph_buf: wgpu::Buffer,
    glyph_cap: usize,
    timestamps: Option<Timestamps>,
}

impl GpuRenderer {
    /// Attach to a macOS `CAMetalLayer` pointer (`*mut c_void`).
    ///
    /// # Safety
    /// `layer` must be a valid, non-null `CAMetalLayer*` that outlives this renderer.
    #[cfg(target_os = "macos")]
    pub unsafe fn new_metal_layer(
        layer: *mut core::ffi::c_void,
        width: u32,
        height: u32,
        atlas: &mut GlyphAtlas,
    ) -> Result<Self, String> {
        if layer.is_null() {
            return Err("CAMetalLayer pointer is null".into());
        }
        let instance = wgpu::Instance::new(&wgpu::InstanceDescriptor {
            backends: wgpu::Backends::METAL,
            ..Default::default()
        });
        // SAFETY: Caller guarantees `layer` is a live `CAMetalLayer*` for the renderer's lifetime.
        let surface = unsafe {
            instance
                .create_surface_unsafe(wgpu::SurfaceTargetUnsafe::CoreAnimationLayer(layer))
                .map_err(|e| format!("create_surface_unsafe failed: {e}"))?
        };
        let adapter = pollster::block_on(instance.request_adapter(&wgpu::RequestAdapterOptions {
            power_preference: wgpu::PowerPreference::HighPerformance,
            compatible_surface: Some(&surface),
            force_fallback_adapter: false,
        }))
        .ok_or_else(|| "no compatible Metal GPU adapter found".to_owned())?;

        let (device, queue) =
            pollster::block_on(adapter.request_device(&wgpu::DeviceDescriptor::default(), None))
                .map_err(|e| format!("request_device failed: {e}"))?;

        let caps = surface.get_capabilities(&adapter);
        let format = caps
            .formats
            .iter()
            .copied()
            .find(|f| *f == wgpu::TextureFormat::Bgra8UnormSrgb)
            .or_else(|| caps.formats.iter().copied().find(|f| f.is_srgb()))
            .unwrap_or(caps.formats[0]);

        let alpha_mode = caps
            .alpha_modes
            .iter()
            .copied()
            .find(|m| *m == wgpu::CompositeAlphaMode::Opaque)
            .unwrap_or(caps.alpha_modes[0]);

        // On macOS Metal, `PresentMode::Immediate` sets `CAMetalLayer.displaySyncEnabled = false`,
        // bypassing the layer's ~16 ms vsync presentation queue while WindowServer still composites
        // without tearing and the host's display link paces burst rendering.
        let present_mode = if caps.present_modes.contains(&wgpu::PresentMode::Immediate) {
            wgpu::PresentMode::Immediate
        } else {
            wgpu::PresentMode::Fifo
        };

        let config = wgpu::SurfaceConfiguration {
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT,
            format,
            width: width.max(1),
            height: height.max(1),
            present_mode,
            desired_maximum_frame_latency: 1,
            alpha_mode,
            view_formats: vec![],
        };
        surface.configure(&device, &config);

        let target = GpuTarget::Surface { surface, config };
        Ok(Self::build_pipelines(
            device, queue, target, format, width, height, atlas,
        ))
    }

    /// Create a headless offscreen GPU renderer (for unit tests and benchmarks).
    pub fn new_offscreen(width: u32, height: u32, atlas: &mut GlyphAtlas) -> Result<Self, String> {
        Self::offscreen(width, height, atlas, wgpu::Features::empty())
    }

    /// Offscreen renderer that also records a GPU timestamp at each end of the
    /// render pass, readable through [`GpuRenderer::last_gpu_us`]. Benchmarks
    /// only: the queries add a resolve and a buffer copy to every frame.
    pub(crate) fn new_offscreen_timed(
        width: u32,
        height: u32,
        atlas: &mut GlyphAtlas,
    ) -> Result<Self, String> {
        let mut gpu = Self::offscreen(width, height, atlas, wgpu::Features::TIMESTAMP_QUERY)?;
        gpu.timestamps = Some(Timestamps::new(&gpu.device, &gpu.queue));
        Ok(gpu)
    }

    fn offscreen(
        width: u32,
        height: u32,
        atlas: &mut GlyphAtlas,
        required_features: wgpu::Features,
    ) -> Result<Self, String> {
        let instance = wgpu::Instance::new(&wgpu::InstanceDescriptor {
            backends: wgpu::Backends::PRIMARY,
            ..Default::default()
        });
        let adapter = pollster::block_on(instance.request_adapter(&wgpu::RequestAdapterOptions {
            power_preference: wgpu::PowerPreference::HighPerformance,
            compatible_surface: None,
            force_fallback_adapter: false,
        }))
        .ok_or_else(|| "no GPU adapter available for offscreen rendering".to_owned())?;

        let (device, queue) = pollster::block_on(adapter.request_device(
            &wgpu::DeviceDescriptor {
                required_features,
                ..wgpu::DeviceDescriptor::default()
            },
            None,
        ))
        .map_err(|e| format!("request_device failed: {e}"))?;

        let format = wgpu::TextureFormat::Bgra8UnormSrgb;
        let w = width.max(1);
        let h = height.max(1);
        let (texture, view) = Self::create_offscreen_target(&device, w, h, format);
        let target = GpuTarget::Offscreen {
            texture,
            view,
            width: w,
            height: h,
        };
        Ok(Self::build_pipelines(
            device, queue, target, format, w, h, atlas,
        ))
    }

    fn create_offscreen_target(
        device: &wgpu::Device,
        width: u32,
        height: u32,
        format: wgpu::TextureFormat,
    ) -> (wgpu::Texture, wgpu::TextureView) {
        let texture = device.create_texture(&wgpu::TextureDescriptor {
            label: Some("nd7-offscreen-target"),
            size: wgpu::Extent3d {
                width,
                height,
                depth_or_array_layers: 1,
            },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format,
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::COPY_SRC,
            view_formats: &[],
        });
        let view = texture.create_view(&wgpu::TextureViewDescriptor::default());
        (texture, view)
    }

    fn build_pipelines(
        device: wgpu::Device,
        queue: wgpu::Queue,
        target: GpuTarget,
        format: wgpu::TextureFormat,
        width: u32,
        height: u32,
        atlas: &mut GlyphAtlas,
    ) -> Self {
        let shader = device.create_shader_module(wgpu::ShaderModuleDescriptor {
            label: Some("nd7-render-shader"),
            source: wgpu::ShaderSource::Wgsl(include_str!("shader.wgsl").into()),
        });

        let globals_init = GlobalsUniform {
            viewport_size: [width.max(1) as f32, height.max(1) as f32],
            _pad: [0.0; 2],
        };
        let globals_buf = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("nd7-globals"),
            size: std::mem::size_of::<GlobalsUniform>() as u64,
            usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });
        queue.write_buffer(&globals_buf, 0, bytemuck::bytes_of(&globals_init));

        let globals_bgl = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("nd7-globals-bgl"),
            entries: &[wgpu::BindGroupLayoutEntry {
                binding: 0,
                visibility: wgpu::ShaderStages::VERTEX,
                ty: wgpu::BindingType::Buffer {
                    ty: wgpu::BufferBindingType::Uniform,
                    has_dynamic_offset: false,
                    min_binding_size: None,
                },
                count: None,
            }],
        });
        let globals_bind_group = device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("nd7-globals-bg"),
            layout: &globals_bgl,
            entries: &[wgpu::BindGroupEntry {
                binding: 0,
                resource: globals_buf.as_entire_binding(),
            }],
        });

        let atlas_bind_group_layout =
            device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
                label: Some("nd7-atlas-bgl"),
                entries: &[
                    wgpu::BindGroupLayoutEntry {
                        binding: 0,
                        visibility: wgpu::ShaderStages::FRAGMENT,
                        ty: wgpu::BindingType::Texture {
                            sample_type: wgpu::TextureSampleType::Float { filterable: true },
                            view_dimension: wgpu::TextureViewDimension::D2,
                            multisampled: false,
                        },
                        count: None,
                    },
                    wgpu::BindGroupLayoutEntry {
                        binding: 1,
                        visibility: wgpu::ShaderStages::FRAGMENT,
                        ty: wgpu::BindingType::Texture {
                            sample_type: wgpu::TextureSampleType::Float { filterable: true },
                            view_dimension: wgpu::TextureViewDimension::D2,
                            multisampled: false,
                        },
                        count: None,
                    },
                    wgpu::BindGroupLayoutEntry {
                        binding: 2,
                        visibility: wgpu::ShaderStages::FRAGMENT,
                        ty: wgpu::BindingType::Sampler(wgpu::SamplerBindingType::Filtering),
                        count: None,
                    },
                ],
            });

        let atlas_sampler = device.create_sampler(&wgpu::SamplerDescriptor {
            label: Some("nd7-atlas-sampler"),
            mag_filter: wgpu::FilterMode::Linear,
            min_filter: wgpu::FilterMode::Linear,
            ..Default::default()
        });

        let mut mask_tex = GpuAtlasTexture::create(
            &device,
            "nd7-mask-atlas",
            atlas.mask_atlas().size(),
            wgpu::TextureFormat::R8Unorm,
        );
        let mut color_tex = GpuAtlasTexture::create(
            &device,
            "nd7-color-atlas",
            atlas.color_atlas().size(),
            wgpu::TextureFormat::Rgba8UnormSrgb,
        );
        mask_tex.sync(&device, &queue, "nd7-mask-atlas", atlas.mask_atlas_mut());
        color_tex.sync(&device, &queue, "nd7-color-atlas", atlas.color_atlas_mut());

        let atlas_bind_group = Self::create_atlas_bind_group(
            &device,
            &atlas_bind_group_layout,
            &mask_tex.view,
            &color_tex.view,
            &atlas_sampler,
        );

        let blend = Some(wgpu::BlendState::ALPHA_BLENDING);

        let rect_layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
            label: Some("nd7-rect-layout"),
            bind_group_layouts: &[&globals_bgl],
            push_constant_ranges: &[],
        });
        let rect_pipeline = device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
            label: Some("nd7-rect-pipeline"),
            layout: Some(&rect_layout),
            vertex: wgpu::VertexState {
                module: &shader,
                entry_point: Some("vs_rect"),
                compilation_options: Default::default(),
                buffers: &[wgpu::VertexBufferLayout {
                    array_stride: std::mem::size_of::<RectInstance>() as u64,
                    step_mode: wgpu::VertexStepMode::Instance,
                    attributes: &wgpu::vertex_attr_array![
                        0 => Float32x2,
                        1 => Float32x2,
                        2 => Float32x4,
                    ],
                }],
            },
            fragment: Some(wgpu::FragmentState {
                module: &shader,
                entry_point: Some("fs_rect"),
                compilation_options: Default::default(),
                targets: &[Some(wgpu::ColorTargetState {
                    format,
                    blend,
                    write_mask: wgpu::ColorWrites::ALL,
                })],
            }),
            primitive: wgpu::PrimitiveState::default(),
            depth_stencil: None,
            multisample: wgpu::MultisampleState::default(),
            multiview: None,
            cache: None,
        });

        let glyph_layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
            label: Some("nd7-glyph-layout"),
            bind_group_layouts: &[&globals_bgl, &atlas_bind_group_layout],
            push_constant_ranges: &[],
        });
        let glyph_pipeline = device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
            label: Some("nd7-glyph-pipeline"),
            layout: Some(&glyph_layout),
            vertex: wgpu::VertexState {
                module: &shader,
                entry_point: Some("vs_glyph"),
                compilation_options: Default::default(),
                buffers: &[wgpu::VertexBufferLayout {
                    array_stride: std::mem::size_of::<GlyphInstance>() as u64,
                    step_mode: wgpu::VertexStepMode::Instance,
                    attributes: &wgpu::vertex_attr_array![
                        0 => Float32x2,
                        1 => Float32x2,
                        2 => Float32x2,
                        3 => Float32x2,
                        4 => Float32x4,
                        5 => Uint32,
                    ],
                }],
            },
            fragment: Some(wgpu::FragmentState {
                module: &shader,
                entry_point: Some("fs_glyph"),
                compilation_options: Default::default(),
                targets: &[Some(wgpu::ColorTargetState {
                    format,
                    blend,
                    write_mask: wgpu::ColorWrites::ALL,
                })],
            }),
            primitive: wgpu::PrimitiveState::default(),
            depth_stencil: None,
            multisample: wgpu::MultisampleState::default(),
            multiview: None,
            cache: None,
        });

        let rect_cap = 512usize;
        let rect_buf = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("nd7-rect-instances"),
            size: (rect_cap * std::mem::size_of::<RectInstance>()) as u64,
            usage: wgpu::BufferUsages::VERTEX | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });

        let glyph_cap = 4096usize;
        let glyph_buf = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("nd7-glyph-instances"),
            size: (glyph_cap * std::mem::size_of::<GlyphInstance>()) as u64,
            usage: wgpu::BufferUsages::VERTEX | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });

        Self {
            device,
            queue,
            target,
            format,
            globals_buf,
            globals_bind_group,
            atlas_bind_group_layout,
            atlas_sampler,
            mask_tex,
            color_tex,
            atlas_bind_group,
            rect_pipeline,
            glyph_pipeline,
            rect_buf,
            rect_cap,
            glyph_buf,
            glyph_cap,
            timestamps: None,
        }
    }

    fn create_atlas_bind_group(
        device: &wgpu::Device,
        layout: &wgpu::BindGroupLayout,
        mask_view: &wgpu::TextureView,
        color_view: &wgpu::TextureView,
        sampler: &wgpu::Sampler,
    ) -> wgpu::BindGroup {
        device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("nd7-atlas-bg"),
            layout,
            entries: &[
                wgpu::BindGroupEntry {
                    binding: 0,
                    resource: wgpu::BindingResource::TextureView(mask_view),
                },
                wgpu::BindGroupEntry {
                    binding: 1,
                    resource: wgpu::BindingResource::TextureView(color_view),
                },
                wgpu::BindGroupEntry {
                    binding: 2,
                    resource: wgpu::BindingResource::Sampler(sampler),
                },
            ],
        })
    }

    /// Resize the GPU surface or offscreen render target.
    pub fn resize(&mut self, width: u32, height: u32) {
        let w = width.max(1);
        let h = height.max(1);
        match &mut self.target {
            #[cfg(target_os = "macos")]
            GpuTarget::Surface { surface, config } => {
                if config.width != w || config.height != h {
                    config.width = w;
                    config.height = h;
                    surface.configure(&self.device, config);
                }
            }
            GpuTarget::Offscreen {
                texture,
                view,
                width: tw,
                height: th,
            } => {
                if *tw != w || *th != h {
                    let (new_tex, new_view) =
                        Self::create_offscreen_target(&self.device, w, h, self.format);
                    *texture = new_tex;
                    *view = new_view;
                    *tw = w;
                    *th = h;
                }
            }
        }
        let globals = GlobalsUniform {
            viewport_size: [w as f32, h as f32],
            _pad: [0.0; 2],
        };
        self.queue
            .write_buffer(&self.globals_buf, 0, bytemuck::bytes_of(&globals));
    }

    /// Upload dirty atlas data + scene instances and render/present one frame.
    pub fn render(&mut self, scene: &Scene, atlas: &mut GlyphAtlas) -> Result<(), String> {
        // 1. Sync atlases to GPU (incremental dirty-row upload).
        let mask_recreated = self.mask_tex.sync(
            &self.device,
            &self.queue,
            "nd7-mask-atlas",
            atlas.mask_atlas_mut(),
        );
        let color_recreated = self.color_tex.sync(
            &self.device,
            &self.queue,
            "nd7-color-atlas",
            atlas.color_atlas_mut(),
        );
        if mask_recreated || color_recreated {
            self.atlas_bind_group = Self::create_atlas_bind_group(
                &self.device,
                &self.atlas_bind_group_layout,
                &self.mask_tex.view,
                &self.color_tex.view,
                &self.atlas_sampler,
            );
        }

        // 2. Grow and upload instance buffers.
        if scene.rects.len() > self.rect_cap {
            self.rect_cap = scene.rects.len().next_power_of_two();
            self.rect_buf = self.device.create_buffer(&wgpu::BufferDescriptor {
                label: Some("nd7-rect-instances"),
                size: (self.rect_cap * std::mem::size_of::<RectInstance>()) as u64,
                usage: wgpu::BufferUsages::VERTEX | wgpu::BufferUsages::COPY_DST,
                mapped_at_creation: false,
            });
        }
        if !scene.rects.is_empty() {
            self.queue
                .write_buffer(&self.rect_buf, 0, bytemuck::cast_slice(&scene.rects));
        }

        if scene.glyphs.len() > self.glyph_cap {
            self.glyph_cap = scene.glyphs.len().next_power_of_two();
            self.glyph_buf = self.device.create_buffer(&wgpu::BufferDescriptor {
                label: Some("nd7-glyph-instances"),
                size: (self.glyph_cap * std::mem::size_of::<GlyphInstance>()) as u64,
                usage: wgpu::BufferUsages::VERTEX | wgpu::BufferUsages::COPY_DST,
                mapped_at_creation: false,
            });
        }
        if !scene.glyphs.is_empty() {
            self.queue
                .write_buffer(&self.glyph_buf, 0, bytemuck::cast_slice(&scene.glyphs));
        }

        // 3. Acquire render target view and record commands.
        let mut encoder = self
            .device
            .create_command_encoder(&wgpu::CommandEncoderDescriptor {
                label: Some("nd7-frame-encoder"),
            });

        let clear = wgpu::Color {
            r: scene.clear_color[0],
            g: scene.clear_color[1],
            b: scene.clear_color[2],
            a: scene.clear_color[3],
        };

        match &self.target {
            #[cfg(target_os = "macos")]
            GpuTarget::Surface { surface, config } => {
                let frame = match surface.get_current_texture() {
                    Ok(frame) => frame,
                    Err(wgpu::SurfaceError::Lost | wgpu::SurfaceError::Outdated) => {
                        surface.configure(&self.device, config);
                        surface
                            .get_current_texture()
                            .map_err(|e| format!("surface acquire failed after reconfigure: {e}"))?
                    }
                    Err(e) => return Err(format!("surface acquire failed: {e}")),
                };
                let view = frame
                    .texture
                    .create_view(&wgpu::TextureViewDescriptor::default());
                self.record_pass(&mut encoder, &view, clear, scene);
                self.queue.submit(Some(encoder.finish()));
                frame.present();
            }
            GpuTarget::Offscreen { view, .. } => {
                self.record_pass(&mut encoder, view, clear, scene);
                if let Some(ts) = &self.timestamps {
                    encoder.resolve_query_set(&ts.set, 0..2, &ts.resolve, 0);
                    encoder.copy_buffer_to_buffer(&ts.resolve, 0, &ts.readback, 0, TIMESTAMP_BYTES);
                }
                self.queue.submit(Some(encoder.finish()));
            }
        }

        Ok(())
    }

    /// Block until all submitted GPU work completes (used by offscreen benchmarks/readback).
    ///
    /// On Metal, `wgpu-hal` polls the command buffer's status in a loop with a
    /// 1 ms `thread::sleep` between checks, so this costs at least one sleep
    /// tick whenever the frame has not already finished. Timing a frame with
    /// it measures that tick, not the GPU; use the timestamps a timed
    /// offscreen renderer records instead.
    pub fn wait_idle(&self) {
        self.device.poll(wgpu::Maintain::Wait);
    }

    /// GPU time of the last rendered frame in microseconds, measured by the
    /// timestamps written at the render pass boundaries.
    ///
    /// `None` unless the renderer came from [`GpuRenderer::new_offscreen_timed`].
    /// Call it after [`GpuRenderer::wait_idle`], or it reads the frame before.
    pub(crate) fn last_gpu_us(&self) -> Option<f64> {
        let ts = self.timestamps.as_ref()?;
        let slice = ts.readback.slice(..);
        slice.map_async(wgpu::MapMode::Read, |_| {});
        self.device.poll(wgpu::Maintain::Wait);
        let view = slice.get_mapped_range();
        let start = u64::from_le_bytes(view[0..8].try_into().ok()?);
        let end = u64::from_le_bytes(view[8..16].try_into().ok()?);
        drop(view);
        ts.readback.unmap();
        Some(end.saturating_sub(start) as f64 * f64::from(ts.period_ns) / 1000.0)
    }

    /// Read back the offscreen target as tightly packed BGRA8 rows.
    ///
    /// Returns `None` when this renderer draws to a window surface instead.
    pub fn readback_offscreen(&self) -> Option<(u32, u32, Vec<u8>)> {
        let GpuTarget::Offscreen {
            texture,
            width,
            height,
            ..
        } = &self.target
        else {
            return None;
        };
        let w = *width;
        let h = *height;
        let unpadded_bpr = w * 4;
        let align = wgpu::COPY_BYTES_PER_ROW_ALIGNMENT;
        let padded_bpr = unpadded_bpr.div_ceil(align) * align;

        let staging = self.device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("nd7-readback"),
            size: u64::from(padded_bpr * h),
            usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
            mapped_at_creation: false,
        });

        let mut encoder = self
            .device
            .create_command_encoder(&wgpu::CommandEncoderDescriptor::default());
        encoder.copy_texture_to_buffer(
            wgpu::TexelCopyTextureInfo {
                texture,
                mip_level: 0,
                origin: wgpu::Origin3d::ZERO,
                aspect: wgpu::TextureAspect::All,
            },
            wgpu::TexelCopyBufferInfo {
                buffer: &staging,
                layout: wgpu::TexelCopyBufferLayout {
                    offset: 0,
                    bytes_per_row: Some(padded_bpr),
                    rows_per_image: Some(h),
                },
            },
            wgpu::Extent3d {
                width: w,
                height: h,
                depth_or_array_layers: 1,
            },
        );
        self.queue.submit(Some(encoder.finish()));

        let slice = staging.slice(..);
        let (tx, rx) = std::sync::mpsc::channel();
        slice.map_async(wgpu::MapMode::Read, move |res| {
            let _ = tx.send(res);
        });
        self.device.poll(wgpu::Maintain::Wait);
        rx.recv().ok()?.ok()?;

        let data = slice.get_mapped_range();
        let mut out = Vec::with_capacity((unpadded_bpr * h) as usize);
        for row in 0..h {
            let start = (row * padded_bpr) as usize;
            out.extend_from_slice(&data[start..start + unpadded_bpr as usize]);
        }
        drop(data);
        staging.unmap();
        Some((w, h, out))
    }

    fn record_pass(
        &self,
        encoder: &mut wgpu::CommandEncoder,
        view: &wgpu::TextureView,
        clear: wgpu::Color,
        scene: &Scene,
    ) {
        let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
            label: Some("nd7-main-pass"),
            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                view,
                resolve_target: None,
                ops: wgpu::Operations {
                    load: wgpu::LoadOp::Clear(clear),
                    store: wgpu::StoreOp::Store,
                },
            })],
            depth_stencil_attachment: None,
            timestamp_writes: self
                .timestamps
                .as_ref()
                .map(|ts| wgpu::RenderPassTimestampWrites {
                    query_set: &ts.set,
                    beginning_of_pass_write_index: Some(0),
                    end_of_pass_write_index: Some(1),
                }),
            occlusion_query_set: None,
        });

        if !scene.rects.is_empty() {
            pass.set_pipeline(&self.rect_pipeline);
            pass.set_bind_group(0, &self.globals_bind_group, &[]);
            pass.set_vertex_buffer(0, self.rect_buf.slice(..));
            pass.draw(0..6, 0..(scene.rects.len() as u32));
        }

        if !scene.glyphs.is_empty() {
            pass.set_pipeline(&self.glyph_pipeline);
            pass.set_bind_group(0, &self.globals_bind_group, &[]);
            pass.set_bind_group(1, &self.atlas_bind_group, &[]);
            pass.set_vertex_buffer(0, self.glyph_buf.slice(..));
            pass.draw(0..6, 0..(scene.glyphs.len() as u32));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::font::FontEngine;
    use nd7term::{Config, RenderState, Terminal};

    #[test]
    fn offscreen_gpu_renders_non_empty_pixels() {
        let mut term = Terminal::new(Config::new(40, 10));
        term.feed(b"\x1b[1;32mHello Metal!\x1b[0m \xF0\x9F\xA6\x80");
        let mut render_state = RenderState::new();
        render_state.update(&mut term);

        let mut fonts = FontEngine::new(16.0, 2.0, None);
        let mut atlas = GlyphAtlas::new();
        let mut scene = Scene::new();
        scene.build(&render_state, &mut fonts, &mut atlas, true, (8.0, 8.0));

        let Ok(mut gpu) = GpuRenderer::new_offscreen(640, 320, &mut atlas) else {
            // Headless Linux CI runners without a GPU adapter skip GPU readback gracefully.
            return;
        };
        gpu.render(&scene, &mut atlas).expect("offscreen render");
        let (w, h, pixels) = gpu.readback_offscreen().expect("readback");
        assert_eq!(pixels.len(), (w * h * 4) as usize);
        // Verify non-background (non-zero RGB) pixels were actually drawn!
        let lit_pixels = pixels
            .as_chunks::<4>()
            .0
            .iter()
            .filter(|px| px[0] > 10 || px[1] > 10 || px[2] > 10)
            .count();
        assert!(
            lit_pixels > 100,
            "expected rendered glyphs/cursor pixels, got {lit_pixels}"
        );
    }
}
