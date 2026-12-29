// The liquid shape of a list card, handed from SpringBoard to the renderer in backboardd for every frame of
// its animation: three notify states of four 16-bit ratios of the glass view (the "canvas").
#ifndef XC_MORPH_STATE_H
#define XC_MORPH_STATE_H
#include <notify.h>
#include <stdint.h>

typedef struct {
    float cx, cy, w, h;          // blob: centre and size
    float rx, ry, dropX, dropY;  // blob corner radii, centre of the drop on the tile
    float dropR, tie, veil, on;  // drop radius and smooth-union width (both of canvas width), white veil, 1 = live
} XCMorphState;

static inline int xcMorphToken(int i) {   // 0...2 the state, 3 "the renderer can draw it"
    static const char *const name[4] = { "xenon.ios26cc.morph.0", "xenon.ios26cc.morph.1",
                                         "xenon.ios26cc.morph.2", "xenon.ios26cc.morph.ready" };
    static int token[4], have[4];
    if (!have[i]) { if (notify_register_check(name[i], &token[i]) != NOTIFY_STATUS_OK) return -1; have[i] = 1; }
    return token[i];
}

static inline void xcMorphWrite(const XCMorphState *s) {
    const float *v = &s->cx;
    for (int i = 0; i < 3; i++) {
        uint64_t packed = 0;
        for (int j = 0; j < 4; j++) {
            float t = (v[i * 4 + j] + 0.5f) / 2.0f;
            t = t > 0.0f ? (t < 1.0f ? t : 1.0f) : 0.0f;
            packed = (packed << 16) | (uint64_t)(t * 65535.0f + 0.5f);
        }
        int token = xcMorphToken(i);
        if (token >= 0) notify_set_state(token, packed);
    }
}

static inline int xcMorphRead(XCMorphState *s) {
    float *v = &s->cx;
    for (int i = 0; i < 3; i++) {
        uint64_t packed = 0;
        int token = xcMorphToken(i);
        if (token < 0 || notify_get_state(token, &packed) != NOTIFY_STATUS_OK || !packed) return 0;
        for (int j = 0; j < 4; j++)
            v[i * 4 + j] = (float)((packed >> (48 - 16 * j)) & 0xffff) / 65535.0f * 2.0f - 0.5f;
    }
    return s->on > 0.5f;
}
#endif
