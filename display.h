#pragma once
#define GL_GLEXT_PROTOTYPES
#include <GL/gl.h>
#include <gbm.h>
#include <stdint.h>
struct wl_display;
struct wl_resource;
const char *render_node_path(void);
struct gbm_device *graphics_init(void);
void graphics_finish(void);
void display_resize(int width,int height);
GLuint texture_from_fd(int fd,uint32_t stride,uint64_t modifier);
// Returns 0 and leaves no usable texture if the driver rejects the buffer.
int import_window(int fd,int width,int height,uint32_t format,uint32_t offset,
                   uint32_t stride,uint64_t modifier);
GLuint stage_window(int width,int height);
// Copy a rectangle of the client buffer into the staged image, then read from
// that image, so the viewer and the staged image always get the same pixels.
int stage_tile(int x,int y,int w,int h);
int read_staged(void);
int sparse_damage(int *x,int *y,int *w,int *h);
void dma_global(struct wl_display *display);
GLuint dma_texture(struct wl_resource *buffer);
GLuint stage_texture(void);
int dma_scene(int fd,int paced);
