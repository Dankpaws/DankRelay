// Private Wayland seat: no global input devices or access to the local console.
#include <wlr/interfaces/wlr_keyboard.h>
#include <wlr/types/wlr_seat.h>
#include <wlr/types/wlr_pointer_constraints_v1.h>
#include <wlr/types/wlr_relative_pointer_v1.h>
#include <linux/input-event-codes.h>
#include <unistd.h>
#include <math.h>
#include <ctype.h>
#include <limits.h>
#define SHM_ONLY
#include "gpu.h"

static struct wlr_keyboard kb;
static struct wlr_seat *seat;
static struct wlr_relative_pointer_manager_v1 *relative;
static struct wlr_pointer_constraints_v1 *constraints;
static struct wl_listener new_constraint;
static struct wl_event_source *source;
static struct wlr_surface *focus;
static int down[256],buttons[5];
static double x=W/2,y=H/2;
extern void set_stream(int);
extern void request_idr(void);
extern void set_bitrate(unsigned);
extern void switch_codec(int);
extern void resize_output(int,int);
extern void settle_hold(void);

static struct wlr_pointer_constraint_v1 *locked;
static struct wl_listener lock_destroy;

static void lock_destroyed(struct wl_listener *listener,void *data);
static void track_lock(struct wlr_pointer_constraint_v1 *p) {
    if(locked) wl_list_remove(&lock_destroy.link);
    locked=p && p->type==WLR_POINTER_CONSTRAINT_V1_LOCKED?p:NULL;
    if(locked) {
        lock_destroy.notify=lock_destroyed;
        wl_signal_add(&locked->events.destroy,&lock_destroy);
    }
}
static void lock_destroyed(struct wl_listener *listener,void *data) {
    track_lock(NULL);
}
int input_locked(void) {
    return locked!=NULL;
}

static void key(int code,int pressed,uint32_t ms) {
    if(code<1 || code>=256 || down[code]==pressed) return;
    down[code]=pressed;
    struct wlr_keyboard_key_event e={.time_msec=ms,.keycode=code,
        .update_state=true,.state=pressed?WL_KEYBOARD_KEY_STATE_PRESSED:WL_KEYBOARD_KEY_STATE_RELEASED};
    wlr_keyboard_notify_key(&kb,&e);
    wlr_seat_keyboard_notify_key(seat,e.time_msec,code,e.state);
    wlr_seat_keyboard_notify_modifiers(seat,&kb.modifiers);
}
static void button(int n,int pressed,uint32_t ms) {
    if(n<0 || n>=5 || buttons[n]==pressed) return;
    buttons[n]=pressed;
    wlr_seat_pointer_notify_button(seat,ms,BTN_LEFT+n,
        pressed?WL_POINTER_BUTTON_STATE_PRESSED:WL_POINTER_BUTTON_STATE_RELEASED);
    wlr_seat_pointer_notify_frame(seat);
}
static void release_all(uint32_t ms) {
    for(int i=1;i<256;i++) key(i,0,ms);
    for(int i=0;i<5;i++) button(i,0,ms);
}
static void constraint(struct wl_listener *l,void *data) {
    struct wlr_pointer_constraint_v1 *p=data;
    if(p->surface==focus && p->seat==seat) {
        track_lock(p);
        wlr_pointer_constraint_v1_send_activated(p);
    }
}

struct batch {
    uint64_t us;
    char motion;
    double dx,dy;
};
static void flush_motion(struct batch *batch) {
    if(!batch->motion) return;
    double dx=batch->dx,dy=batch->dy;
    wlr_relative_pointer_manager_v1_send_relative_motion(relative,seat,batch->us,dx,dy,dx,dy);
    if(!input_locked()) wlr_seat_pointer_notify_motion(seat,batch->us/1000,x,y);
    wlr_seat_pointer_notify_frame(seat);
    batch->motion=0;
    batch->dx=batch->dy=0;
}
static int parse_pair(const char *s,double *a,double *b) {
    char *end;
    *a=strtod(s,&end);
    if(end==s || !isfinite(*a) || !isspace((unsigned char)*end)) return 0;
    s=end;
    *b=strtod(s,&end);
    if(end==s || !isfinite(*b)) return 0;
    while(isspace((unsigned char)*end)) end++;
    return !*end;
}
static void event(const char *s,struct batch *batch) {
    if(batch->motion && batch->motion!=*s) flush_motion(batch);
    uint32_t ms=batch->us/1000;
    if(*s=='U' || *s=='D' || *s=='S') {
        release_all(ms);
        if(*s=='D') set_bitrate(60000000);  // The next viewer starts fresh.
        if(*s!='U') set_stream(*s=='S');
        return;
    }
    if(*s=='Y') { request_idr(); return; }  // Congestion resync without releasing held input.
    if(*s=='N') { settle_hold(); return; }  // The bridge is backed up.
    if(*s=='Q') { set_bitrate(strtoul(s+1,NULL,10)); return; }
    if(*s=='V' && (s[1]=='0' || s[1]=='1') && !s[2]) { switch_codec(s[1]=='1'); return; }
    double a,b;
    if(!parse_pair(s+1,&a,&b)) {
        flush_motion(batch);
        return;
    }
    if(*s=='G') {
        if(a>=INT_MIN && a<=INT_MAX && b>=INT_MIN && b<=INT_MAX)
            resize_output((int)a,(int)b);
        return;
    }
    if(!focus || fabs(a)>65535 || fabs(b)>65535) {
        flush_motion(batch);
        return;
    }
    switch(*s) {
    case 'K': key(a,b!=0,ms); break;
    case 'B': button(a,b!=0,ms); break;
    case 'A': case 'R': {
        double dx=*s=='A'?a-x:a, dy=*s=='A'?b-y:b;
        batch->motion=*s;
        batch->dx+=dx;
        batch->dy+=dy;
        // Clamp each step so reversing at an edge preserves the cursor position.
        if(!input_locked()) {
            x=fmin(CUR_W-1,fmax(0,x+dx)); y=fmin(CUR_H-1,fmax(0,y+dy));
        }
        break;
    }
    case 'W':
        wlr_seat_pointer_notify_axis(seat,ms,a?WL_POINTER_AXIS_HORIZONTAL_SCROLL:
            WL_POINTER_AXIS_VERTICAL_SCROLL,b*15,(int)b*120,WL_POINTER_AXIS_SOURCE_WHEEL,
            WL_POINTER_AXIS_RELATIVE_DIRECTION_IDENTICAL);
        wlr_seat_pointer_notify_frame(seat);
        break;
    case 'P':
        wlr_seat_pointer_notify_axis(seat,ms,a?WL_POINTER_AXIS_HORIZONTAL_SCROLL:
            WL_POINTER_AXIS_VERTICAL_SCROLL,b,0,WL_POINTER_AXIS_SOURCE_FINGER,
            WL_POINTER_AXIS_RELATIVE_DIRECTION_IDENTICAL);
        wlr_seat_pointer_notify_frame(seat);
        break;
    }
}
static int receive(int fd,uint32_t mask,void *data) {
    static char line[80];
    static size_t used;
    char buf[4096];
    ssize_t n=read(fd,buf,sizeof buf);
    if(n<=0) { release_all((uint32_t)(uint64_t)now()); wl_display_terminate(data); return 0; }
    struct batch batch={.us=(uint64_t)(now()*1000)};
    for(ssize_t i=0;i<n;i++) {
        if(buf[i]=='\n') {
            line[used]=0;
            if(used) event(line,&batch);
            used=0;
        } else if(used<sizeof line-1) line[used++]=buf[i];
        else exit(1);
    }
    flush_motion(&batch);
    return 0;
}
void input_init(struct wl_display *d,struct wlr_seat *s) {
    seat=s;
    static const struct wlr_keyboard_impl impl={.name="DankRelay"};
    wlr_keyboard_init(&kb,&impl,"DankRelay");
    struct xkb_context *ctx=xkb_context_new(XKB_CONTEXT_NO_FLAGS);
    struct xkb_keymap *map=xkb_keymap_new_from_names(ctx,NULL,XKB_KEYMAP_COMPILE_NO_FLAGS);
    if(!map || !wlr_keyboard_set_keymap(&kb,map)) exit(1);
    xkb_keymap_unref(map);
    xkb_context_unref(ctx);
    wlr_keyboard_set_repeat_info(&kb,30,400);
    wlr_seat_set_keyboard(seat,&kb);
    wlr_seat_set_capabilities(seat,WL_SEAT_CAPABILITY_KEYBOARD|WL_SEAT_CAPABILITY_POINTER);
    relative=wlr_relative_pointer_manager_v1_create(d);
    constraints=wlr_pointer_constraints_v1_create(d);
    new_constraint.notify=constraint;
    wl_signal_add(&constraints->events.new_constraint,&new_constraint);
    source=wl_event_loop_add_fd(wl_display_get_event_loop(d),0,WL_EVENT_READABLE,receive,d);
    if(!source) exit(1);
}
void input_focus(struct wlr_surface *s) {
    focus=s;
    track_lock(wlr_pointer_constraints_v1_constraint_for_surface(constraints,s,seat));
    wlr_seat_keyboard_notify_enter(seat,s,kb.keycodes,kb.num_keycodes,&kb.modifiers);
    wlr_seat_pointer_notify_enter(seat,s,x,y);
    wlr_seat_pointer_notify_frame(seat);
}
void input_finish(void) {
    track_lock(NULL);
    focus=NULL;
    wl_event_source_remove(source);
    wl_list_remove(&new_constraint.link);
    wlr_seat_set_keyboard(seat,NULL);
    wlr_keyboard_finish(&kb);
}
