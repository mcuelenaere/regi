// SPDX-License-Identifier: AGPL-3.0-or-later
//
// C interface of Regi's RDP core (Rust/regi-rdp, IronRDP underneath).
//
// One session per handle. Each session runs on its own thread, and every callback
// is called on that thread or a helper thread of it, never on the caller's.
// Callbacks must not call regi_rdp_free and must not block waiting for the
// thread that calls regi_rdp_free, or freeing deadlocks.
// Strings passed to callbacks are UTF-8 and valid only during the call.

#ifndef REGI_RDP_H
#define REGI_RDP_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct RegiRdpSession RegiRdpSession;

enum {
    REGI_RDP_CONNECTING = 0,
    REGI_RDP_CONNECTED = 1,
    REGI_RDP_DISCONNECTED = 2,
};

typedef struct {
    void *ctx;
    // A state change. `message` says why, or is NULL.
    void (*on_state)(void *ctx, int32_t state, const char *message);
    // The whole desktop: width * height pixels, 4 bytes each in B, G, R, A order, alpha 0xFF.
    void (*on_frame)(void *ctx, const uint8_t *bgra, uint32_t width, uint32_t height);
    // Text copied on the host, with \n line endings.
    void (*on_clipboard_text)(void *ctx, const char *text);
    // A Microsoft Entra access token from the stored refresh token: POST grant_type=refresh_token
    // with these values (claims and req_cnf only when not NULL; req_cnf also adds token_type=pop)
    // to <authority>/oauth2/v2.0/token. Return the access token in memory from malloc (the core
    // frees it), or NULL when there is none. Store any rotated refresh token. Blocks a helper thread.
    char *(*acquire_token)(void *ctx, const char *authority, const char *client_id, const char *scope,
                           const char *claims, const char *req_cnf);
} RegiRdpCallbacks;

// Connects with the text of a .rdp file. `username` and `password` are the Windows
// credentials for the session host. Returns NULL, after an on_state(DISCONNECTED, reason)
// call on the calling thread, when the file can't be used.
RegiRdpSession *regi_rdp_connect(const char *rdp_file, const char *username, const char *password,
                                 uint16_t width, uint16_t height, RegiRdpCallbacks callbacks);

// Input, sent in call order. Safe to call from any one thread at a time.
// A key by its PC set-1 scancode; `extended` for the E0-prefixed keys (arrows, right Ctrl and Alt, ...).
void regi_rdp_key(RegiRdpSession *session, uint8_t scancode, _Bool extended, _Bool down);
// The pointer at (x, y), each 0...32767 across the desktop, with the buttons now held:
// bit 0 left, bit 1 right, bit 2 middle. Buttons that changed since the last call are pressed or released
// there. Ignored before the first frame, whose size the position scales to.
void regi_rdp_pointer(RegiRdpSession *session, uint16_t x, uint16_t y, uint8_t buttons);
// Wheel notches at the pointer: positive scrolls up or right.
void regi_rdp_wheel(RegiRdpSession *session, int8_t vertical, int8_t horizontal);

// Puts text on the host's clipboard (the host fetches it when something pastes), also after a
// reconnect. Any thread.
void regi_rdp_clipboard_set_text(RegiRdpSession *session, const char *text);

// Disconnects and waits until no callback runs any more. NULL is ignored.
void regi_rdp_free(RegiRdpSession *session);

#ifdef __cplusplus
}
#endif

#endif
