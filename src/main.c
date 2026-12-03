#include "app.h"
#include "ui/pda_shell.h"
#include "ui/radio_ui.h"

#include "lvgl/lvgl.h"

#include <SDL2/SDL.h>

/* Some SDL header/package combinations on this box are older than the
   runtime library and lack the modern event enum - use the documented
   numeric value (SDL 2.0.18+) and the legacy alias as a fallback. */
#ifndef SDL_EVENT_MOUSEWHEEL
#define SDL_EVENT_MOUSEWHEEL 0x403
#endif
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* SDL installs its own SIGTERM/SIGINT handler that tears the video subsystem
   down from signal context - that segfaults on exit. Override it with a plain
   async-signal-safe exit so the service stops cleanly (systemd sends SIGTERM). */
static volatile sig_atomic_t g_quit = 0;
/* set when the SDL window itself is gone: LVGL has already deleted the
   display (and on SDL_QUIT run lv_deinit), so the exit path must not touch
   LVGL objects any more - only the things that live outside it, the player
   child above all. */
static volatile sig_atomic_t g_sdl_gone = 0;
/* Ctrl+V was pressed: the work is deferred to paste_tick, so the clipboard
   read never runs inside the event watch (SDL's X11 clipboard read pumps
   the event loop while waiting for the selection answer - doing that from
   inside SDL_PumpEvents recurses the pump). */
static volatile int g_paste_pending = 0;
static uint32_t g_paste_win = 0;

/* lv_sdl_private.h's declaration - the same call lv_sdl_window.c's poll
   loop makes for every typed character. SDL_PushEvent cannot be used here:
   this box's libSDL2 is a shim over libSDL3 and pushing an app-built event
   walks into the SDL3 side and dereferences NULL (ASan: SDL_PushEvent_REAL,
   zero page). Delivering to the handler directly is the identical input
   path without the broken queue hop. */
void lv_sdl_keyboard_handler(SDL_Event * event);

static void on_term(int sig)
{
    (void)sig;
    g_quit = 1;
}

/* SDL sees the wheel event before LVGL does; forward it to the map. */
static int SDLCALL on_sdl_event(void * userdata, SDL_Event * ev)
{
    LV_UNUSED(userdata);
    if(ev->type == SDL_QUIT) { g_sdl_gone = 1; g_quit = 1; }
    /* the WM close button: SDL_WINDOWEVENT_CLOSE first, SDL_QUIT follows
       when the last window is destroyed. LVGL handles both itself (it
       deletes the display, and with LV_SDL_DIRECT_EXIT would exit(0) from
       inside lv_timer_handler), so quit is flagged here, before that. */
    if(ev->type == SDL_WINDOWEVENT &&
       ev->window.event == SDL_WINDOWEVENT_CLOSE) { g_sdl_gone = 1; g_quit = 1; }
    if(ev->type == SDL_EVENT_MOUSEWHEEL || ev->type == SDL_MOUSEWHEEL) {
        int mx = 0, my = 0;
        SDL_GetMouseState(&mx, &my);
        pda_shell_wheel(ev->wheel.y, mx, my);
    }
    /* the right button is not a thing in LVGL's mouse: the map reads it
        here, to plan the route */
    if(ev->type == SDL_MOUSEBUTTONDOWN && ev->button.button == SDL_BUTTON_RIGHT) {
        pda_shell_right_click(ev->button.x, ev->button.y);
    }
    /* Ctrl+V: flag it here, do the work in paste_tick (see g_paste_pending) */
    if(ev->type == SDL_KEYDOWN && ev->key.keysym.sym == SDLK_v &&
       (ev->key.keysym.mod & KMOD_CTRL) && !ev->key.repeat) {
        g_paste_pending = 1;
        g_paste_win = ev->key.windowID;
    }
    return 1;   /* keep the event for everyone else */
}

/* The paste half of Ctrl+V, run from an LVGL timer: outside any SDL pump,
   so SDL_GetClipboardText's internal wait cannot recurse. Each character
   goes to LVGL's keyboard handler as its own SDL_TEXTINPUT event - exactly
   what natural typing produces - so it lands in whatever text box has focus
   through the identical path a typed string takes: every field, no
   per-field wiring. */
static void paste_tick(lv_timer_t * t)
{
    LV_UNUSED(t);
    if(!g_paste_pending) return;
    g_paste_pending = 0;
    char * clip = SDL_GetClipboardText();
    if(!clip) return;
    size_t n = strlen(clip);
    if(getenv("PDA_DEBUG"))
        fprintf(stderr, "[paste] clipboard %d chars\n", (int)n);
    /* one character per handler call - exactly what natural typing does.
       Bigger chunks fought the keyboard driver's 32-byte buffer (a drain
       that outlives one call makes the next append drop chars); a single
       char can never overflow it. CR/LF/TAB are skipped: every field in
       this build is single-line and Enter means "done", not text. */
    for(size_t i = 0; i < n; i++) {
        char c = clip[i];
        if(c == '\n' || c == '\r' || c == '\t') continue;
        SDL_Event ev;
        SDL_zero(ev);
        ev.type = SDL_TEXTINPUT;
        ev.text.windowID = g_paste_win;
        ev.text.text[0] = c;
        ev.text.text[1] = 0;
        lv_sdl_keyboard_handler(&ev);
    }
    SDL_free(clip);
}

int main(void)
{
    lv_init();

    /* say which build this is: a process that was started before the last
       rebuild keeps the old code, and this is how you tell */
    fprintf(stderr, "[pda] %s\n", PDA_VERSION);

    lv_display_t * disp = lv_sdl_window_create(800, 480);
    /* the version is in the window title: a stale process is then obvious */
    lv_sdl_window_set_title(disp, "PDA // Simulator " PDA_VERSION);

    lv_sdl_mouse_create();
    lv_sdl_keyboard_create();
    /* the wheel is read directly from SDL (see on_sdl_event) so the map can
       zoom towards the cursor - LVGL 9 would route it to the focused object */

    signal(SIGTERM, on_term);
    signal(SIGINT, on_term);
    /* a relay that vanishes mid-write must fail the write, not the process:
       every send() on the new socket paths (and any SSL_write) then comes
       back as EPIPE instead of SIGPIPE killing us mid-tick. The carrier
       suites' "app alive after a dead peer" checks rest on this. */
    signal(SIGPIPE, SIG_IGN);

    SDL_AddEventWatch(on_sdl_event, NULL);

    pda_app_init();

    /* the deferred Ctrl+V: 30 ms is imperceptible and lands the read
       between SDL pumps (see g_paste_pending) */
    lv_timer_create(paste_tick, 30, NULL);

    while(!g_quit) {
        uint32_t idle = lv_timer_handler();
        if(idle > 16) idle = 16;
        lv_sleep_ms(idle);
    }

    /* the music is killed first, and by a call that never goes near LVGL -
       the window was closed, LVGL may already be deinitialized by then */
    if(g_sdl_gone) radio_ui_stop_playback();
    else radio_ui_destroy();
    _exit(0);
    return 0;
}
