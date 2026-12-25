// Single xdg-toplevel integration test. The harness owns a private runtime dir.
#include <wlr/backend/headless.h>
#include <wlr/types/wlr_compositor.h>
#include <wlr/types/wlr_subcompositor.h>
#include <wlr/types/wlr_data_device.h>
#include <wlr/types/wlr_seat.h>
#include <wlr/types/wlr_shm.h>
#include <wlr/types/wlr_linux_dmabuf_v1.h>
#include <wlr/types/wlr_xdg_shell.h>
#include <wlr/types/wlr_output.h>
#include <wlr/types/wlr_viewporter.h>
#include <wlr/types/wlr_single_pixel_buffer_v1.h>
#include <wlr/types/wlr_presentation_time.h>
#include <wlr/types/wlr_xdg_toplevel_icon_v1.h>
#include <wlr/types/wlr_keyboard_shortcuts_inhibit_v1.h>
#include <wlr/render/dmabuf.h>
#include <wlr/util/log.h>
#include <sys/stat.h>
#include <sys/timerfd.h>
#include <unistd.h>
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include "display.h"
#define SHM_ONLY
#include "gpu.h"

extern int app_frame(int,int,int,int,int,int);
static struct wl_display *server;
static struct wlr_output *output;
static struct wlr_xdg_toplevel *window;
static struct wlr_buffer *incoming;
static struct wl_listener created,submitted,applied,destroyed,new_surface;
static struct wl_event_source *resize;
static struct wl_event_source *frame_timer;
static int vblank_fd=-1;
static int waiting_present,vblank_missed;
static struct timespec last_vblank;
static int phase;
static int desktop,plasma,baseline,streaming=1;
static struct wlr_buffer *last;
extern void input_init(struct wl_display *,struct wlr_seat *);
extern void input_focus(struct wlr_surface *);
extern void input_finish(void);
extern int input_locked(void);
extern void reset_stream(void);
extern int set_codec(int);
extern int set_resolution(int,int);
extern int settle_arm(void);
extern int settle_tile(void);
// The encoder and the user's apps share this process's lifetime. In the
// desktop, skip a frame that cannot be captured and restart from a full one.
static int imported,broken;
static struct wl_event_source *recover_timer,*settle_timer;
static void capture_failed(void) {
    if(!desktop) exit(1);
    // Repeated failures must not keep pushing the retry back.
    if(!broken) wl_event_source_timer_update(recover_timer,500);
    broken=1;
}
// A video frame stops the cleanup and starts a new quiet period. Small lossless
// updates leave its timer running.
static void settle_later(void) {
    int ms=settle_arm();
    if(!desktop || ms<0) return;
    wl_event_source_timer_update(settle_timer,ms);
}
static int settle(void *unused) {
    if(!streaming || broken || !imported) return 0;  // The next frame arms it again.
    int ms=settle_tile();
    if(ms<0) capture_failed();
    else if(ms) wl_event_source_timer_update(settle_timer,ms);
    return 0;
}
static void full_frame(void) {
    reset_stream();
    broken=0;
    if(last && imported && !app_frame(CUR_W,CUR_H,0,0,CUR_W,CUR_H)) capture_failed();
    settle_later();
}
static int recover(void *unused) {
    if(broken && streaming) full_frame();
    return 0;
}
static void arm_vblank(int fast) {
    if(vblank_fd<0) return;
    long ns=fast ? 16666667L : 100000000L;
    struct itimerspec its={{0,ns},{0,ns}};
    timerfd_settime(vblank_fd,0,&its,NULL);
}
void set_stream(int on) {
    streaming=on;
    arm_vblank(on);
    if(on) full_frame();
}
void request_idr(void) {
    if(streaming) full_frame();
}
void switch_codec(int av1) {
    if(set_codec(av1) && streaming) full_frame();
}
void resize_output(int nw,int nh) {
    if(!set_resolution(nw,nh)) return;
    struct wlr_output_state st;
    wlr_output_state_init(&st);
    wlr_output_state_set_enabled(&st,true);
    wlr_output_state_set_custom_mode(&st,CUR_W,CUR_H,60000);
    bool ok=wlr_output_commit_state(output,&st);
    wlr_output_state_finish(&st);
    if(!ok) fprintf(stderr,"wlr_output_commit_state(%dx%d) failed\n",CUR_W,CUR_H);
    if(window) wlr_xdg_toplevel_set_size(window,CUR_W,CUR_H);
    if(last) { wlr_buffer_unlock(last); last=NULL; }
    imported=0;
    if(streaming) reset_stream();
}

static int configure(void *unused) {
    phase++;
    wlr_xdg_toplevel_set_size(window,phase==1?CUR_W/2:CUR_W,phase==1?CUR_H/2:CUR_H);
    if(phase==1) wl_event_source_timer_update(resize,800);
    return 0;
}
static void send_present(const struct timespec *grid) {
    struct timespec ts;
    if(grid && (grid->tv_sec || grid->tv_nsec)) ts=*grid;
    else clock_gettime(CLOCK_MONOTONIC,&ts);
    wlr_surface_send_frame_done(window->base->surface,&ts);
    if(plasma) {
        static uint64_t frame;
        struct wlr_presentation_feedback *f=wlr_presentation_surface_sampled(window->base->surface);
        if(f) {
            struct wlr_presentation_event event={.output=output,.tv_sec=ts.tv_sec,
                .tv_nsec=ts.tv_nsec,.refresh=16666667,.seq=++frame};
            wlr_presentation_feedback_send_presented(f,&event);
            wlr_presentation_feedback_destroy(f);
        }
    }
    waiting_present=0;
    vblank_missed=0;
}
static int on_vblank(int fd,uint32_t mask,void *unused) {
    uint64_t ticks=0;
    if(read(fd,&ticks,sizeof ticks)<=0) return 0;
    clock_gettime(CLOCK_MONOTONIC,&last_vblank);
    if(!window) return 0;
    if(waiting_present) send_present(&last_vblank);
    else vblank_missed=1;
    return 0;
}
static void submit(struct wl_listener *l,void *data) {
    struct wlr_surface *s=window->base->surface;
    // This fixture uses implicit sync and no deferred surface transactions.
    // Retain the submitted buffer across wlroots' transition to current state.
    if(incoming) {
        if(!desktop) exit(1);
        wlr_buffer_unlock(incoming);
        incoming=NULL;
    }
    if(s->pending.buffer) incoming=wlr_buffer_lock(s->pending.buffer);
}
// KWin commits a solid root with synchronized child planes. Capture only
// the composed full-size plane, never the independent hardware cursor.
struct plane {
    struct wl_listener submit,commit,destroy;
    struct wlr_surface *surface;
    struct wlr_buffer *pending;
};
static void watch_submit(struct wl_listener *l,void *data) {
    struct plane *p=wl_container_of(l,p,submit);
    struct wlr_buffer *b=p->surface->pending.buffer;
    if(!b || !window || p->surface==window->base->surface ||
       b->width!=CUR_W || b->height!=CUR_H) return;
    if(p->pending) wlr_buffer_unlock(p->pending);
    p->pending=wlr_buffer_lock(b);
}
static void capture(struct wlr_surface *s,struct wlr_buffer *b) {
    struct wlr_dmabuf_attributes a;
    if(!wlr_buffer_get_dmabuf(b,&a) || a.n_planes!=1 ||
       (a.format!=GBM_FORMAT_ARGB8888 && a.format!=GBM_FORMAT_XRGB8888) ||
       a.width<1 || a.height<1 || a.width>CUR_W || a.height>CUR_H ||
       s->current.transform!=WL_OUTPUT_TRANSFORM_NORMAL || s->current.scale!=1) {
        fprintf(stderr,"Unsupported application buffer %dx%d\n",b->width,b->height);
        wlr_buffer_unlock(b);
        capture_failed();
        return;
    }
    pixman_box32_t box=*pixman_region32_extents(&s->buffer_damage);
    if(box.x1<0 || box.y1<0 || box.x2>a.width || box.y2>a.height ||
       (desktop && (a.width!=CUR_W || a.height!=CUR_H))) {
        wlr_buffer_unlock(b);
        capture_failed();
        return;
    }
    imported=import_window(dup(a.fd[0]),a.width,a.height,a.format,a.offset[0],a.stride[0],a.modifier);
    // Nested KWin 6.8.4 on NVIDIA 620 can submit a still-changing DMA-BUF.
    // Its fd already polls readable; no acquire fence arrives. Give the
    // producer a short margin before either glReadPixels or the NVENC copy.
    // Concurrent GPU load exposed incomplete desktop frames at 1 ms.
    // Preserve the measured game path while the nested pointer is locked.
    if(plasma && streaming) usleep(input_locked() || baseline ? 1000 : 2500);
    if(desktop) {
        if(last) wlr_buffer_unlock(last);
        last=b;
    }
    if(!imported) capture_failed();
    else if(streaming && !broken &&
            !app_frame(a.width,a.height,box.x1,box.y1,box.x2,box.y2)) capture_failed();
    settle_later();
    if(!desktop) wlr_buffer_unlock(b);
}
static void watch_commit(struct wl_listener *l,void *data) {
    struct plane *p=wl_container_of(l,p,commit);
    if(!p->pending) return;
    capture(p->surface,p->pending);
    p->pending=NULL;
}
static void watch_destroy(struct wl_listener *l,void *data) {
    struct plane *p=wl_container_of(l,p,destroy);
    if(p->pending) wlr_buffer_unlock(p->pending);
    wl_list_remove(&p->submit.link);
    wl_list_remove(&p->commit.link);
    wl_list_remove(&p->destroy.link);
    free(p);
}
static void watch_surface(struct wl_listener *l,void *data) {
    struct plane *p=calloc(1,sizeof *p);
    if(!p) exit(1);
    p->surface=data;
    p->submit.notify=watch_submit;
    p->commit.notify=watch_commit;
    p->destroy.notify=watch_destroy;
    wl_signal_add(&p->surface->events.client_commit,&p->submit);
    wl_signal_add(&p->surface->events.commit,&p->commit);
    wl_signal_add(&p->surface->events.destroy,&p->destroy);
}
static void apply(struct wl_listener *l,void *data) {
    struct wlr_surface *s=window->base->surface;
    if(window->base->initial_commit) {
        wlr_xdg_toplevel_set_size(window,CUR_W,CUR_H);
        wlr_xdg_toplevel_set_activated(window,true);
    }
    if(incoming) {
        static int first=1;
        if(first) {
            first=0;
            wlr_surface_send_enter(s,output);
            if(desktop) input_focus(s);
            else wl_event_source_timer_update(resize,900);
        }
        if(plasma && incoming->width==1 && incoming->height==1) wlr_buffer_unlock(incoming);
        else capture(s,incoming);
        incoming=NULL;
    }
    if(!desktop) send_present(NULL);
    else if(vblank_missed) send_present(&last_vblank);
    else waiting_present=1;
}
static void stop(struct wl_listener *l,void *data) {
    wl_list_remove(&submitted.link);
    wl_list_remove(&applied.link);
    wl_list_remove(&destroyed.link);
    wl_display_terminate(server);
}
static void toplevel(struct wl_listener *l,void *data) {
    if(window) exit(1);
    window=data;
    struct wlr_surface *s=window->base->surface;
    submitted.notify=submit; applied.notify=apply; destroyed.notify=stop;
    wl_signal_add(&s->events.client_commit,&submitted);
    wl_signal_add(&s->events.commit,&applied);
    wl_signal_add(&window->events.destroy,&destroyed);
}
static void feedback(void) {
    struct stat st;
    CHECK(stat(render_node_path(),&st));
    struct wlr_linux_dmabuf_feedback_v1 f={.main_device=st.st_rdev};
    struct wlr_linux_dmabuf_feedback_v1_tranche *t=wlr_linux_dmabuf_feedback_add_tranche(&f);
    if(!t) exit(1);
    t->target_device=st.st_rdev;
    uint32_t formats[]={GBM_FORMAT_ARGB8888,GBM_FORMAT_XRGB8888};
    PFNEGLQUERYDMABUFMODIFIERSEXTPROC query=(PFNEGLQUERYDMABUFMODIFIERSEXTPROC)
        eglGetProcAddress("eglQueryDmaBufModifiersEXT");
    for(int i=0;i<2;i++) {
        EGLuint64KHR mods[128];
        EGLBoolean ext[128];
        EGLint n=0;
        if(!query || !query(eglGetCurrentDisplay(),formats[i],128,mods,ext,&n) ||
           n<1 || n>128) exit(1);
        for(int k=0;k<n;k++) {
            if(!ext[k] && !wlr_drm_format_set_add(&t->formats,formats[i],mods[k])) exit(1);
        }
    }
    if(!wlr_linux_dmabuf_v1_create(server,4,&f)) exit(1);
    wlr_linux_dmabuf_feedback_v1_finish(&f);
}
int run_app(struct wl_display *d) {
    const char *runtime=getenv("XDG_RUNTIME_DIR");
    const char *home=getenv("HOME");
    struct stat dir;
    if(!runtime || !home || strcmp(runtime,home) || stat(runtime,&dir)<0 ||
       !S_ISDIR(dir.st_mode) || dir.st_uid!=getuid() || (dir.st_mode&077)) {
        fprintf(stderr,"Run via make check-terminal with a private runtime directory\n");
        return 1;
    }
    server=d;
    wlr_log_init(WLR_ERROR,NULL);
    struct wl_event_loop *loop=wl_display_get_event_loop(d);
    struct wlr_backend *backend=wlr_headless_backend_create(loop);
    if(!backend) return 1;
    output=wlr_headless_add_output(backend,CUR_W,CUR_H);
    if(!output || !wlr_backend_start(backend)) return 1;
    struct wlr_output_state out_state;
    wlr_output_state_init(&out_state);
    wlr_output_state_set_enabled(&out_state,true);
    wlr_output_state_set_custom_mode(&out_state,CUR_W,CUR_H,60000);
    wlr_output_commit_state(output,&out_state);
    wlr_output_state_finish(&out_state);
    wlr_output_create_global(output,d);
    struct wlr_compositor *compositor=wlr_compositor_create(d,5,NULL);
    wlr_subcompositor_create(d);
    wlr_data_device_manager_create(d);
    struct wlr_seat *seat=wlr_seat_create(d,"seat0");
    desktop=getenv("DR_INTERACTIVE")!=NULL;
    baseline=getenv("DR_BASELINE")!=NULL;
    plasma=getenv("DR_PLASMA")!=NULL;
    if(plasma) {
        new_surface.notify=watch_surface;
        wl_signal_add(&compositor->events.new_surface,&new_surface);
        wlr_viewporter_create(d);
        wlr_single_pixel_buffer_manager_v1_create(d);
        wlr_presentation_create(d,backend,1);
        wlr_xdg_toplevel_icon_manager_v1_create(d,1);
        wlr_keyboard_shortcuts_inhibit_v1_create(d);
    }
    if(desktop) {
        streaming=0;
        input_init(d,seat);
    }
    uint32_t formats[]={GBM_FORMAT_ARGB8888,GBM_FORMAT_XRGB8888};
    wlr_shm_create(d,1,formats,2);
    feedback();
    struct wlr_xdg_shell *shell=wlr_xdg_shell_create(d,3);
    created.notify=toplevel;
    wl_signal_add(&shell->events.new_toplevel,&created);
    resize=wl_event_loop_add_timer(loop,configure,NULL);
    vblank_fd=timerfd_create(CLOCK_MONOTONIC,TFD_NONBLOCK|TFD_CLOEXEC);
    if(vblank_fd<0) return 1;
    arm_vblank(streaming);
    frame_timer=wl_event_loop_add_fd(loop,vblank_fd,WL_EVENT_READABLE,on_vblank,NULL);
    recover_timer=wl_event_loop_add_timer(loop,recover,NULL);
    settle_timer=wl_event_loop_add_timer(loop,settle,NULL);
    if(!frame_timer || !resize || !recover_timer || !settle_timer || wl_display_add_socket(d,"dankrelay-test")<0) return 1;
    fprintf(stderr,"ready\n");
    wl_display_run(d);
    if(plasma) wl_list_remove(&new_surface.link);
    if(last) wlr_buffer_unlock(last);
    if(desktop) input_finish();
    wl_list_remove(&created.link);
    wl_event_source_remove(resize);
    wl_event_source_remove(frame_timer);
    close(vblank_fd);
    wl_event_source_remove(recover_timer);
    wl_event_source_remove(settle_timer);
    return 0;
}
