// The liquid shape a Wi-Fi / Bluetooth list card goes through between its tile and itself, after the
// iOS 27 frame-by-frame references: out of the tile as a droplet (a tall capsule, or a round blob for a
// short card), a small overshoot, then the card; back in through a capsule and a slight squeeze.
#ifndef XC_MORPH_H
#define XC_MORPH_H
#include <math.h>

typedef struct { double x, y, w, h, r; } XCShape;   // centre, size, corner radius

#define XC_MORPH_OPEN_TIME  0.46
#define XC_MORPH_CLOSE_TIME 0.38

static inline double xcMix(double a, double b, double f) { return a + (b - a) * f; }

static inline XCShape xcShape(XCShape a, XCShape b, double fp, double fw, double fh, double r) {
    XCShape s = { xcMix(a.x, b.x, fp), xcMix(a.y, b.y, fp), xcMix(a.w, b.w, fw), xcMix(a.h, b.h, fh), r };
    return s;
}

// The shape at progress u (0...1) on the way from `a` to `b`: a smooth curve through four keys.
static inline XCShape xcMorphAt(XCShape a, XCShape b, double u, int closing) {
    XCShape k[4];
    double t[4] = { 0.0, closing ? 0.45 : 0.34, closing ? 0.78 : 0.70, 1.0 };
    k[0] = a; k[3] = b;
    if (!closing) {
        k[1] = xcShape(a, b, 0.55, 0.40, 0.72, 0.0);
        k[1].r = fmin(k[1].w, k[1].h) * 0.5;
        k[2] = xcShape(a, b, 1.0, 1.0, 1.0, b.r * 1.25);
        k[2].w = b.w * 1.035; k[2].h = b.h * 0.99;
    } else {
        k[1] = xcShape(a, b, 0.60, 0.75, 0.55, 0.0);
        k[1].r = fmin(k[1].w, k[1].h) * 0.5;
        k[2] = b;
        k[2].w = b.w * 0.92; k[2].h = b.h * 1.09;
        k[2].r = fmin(k[2].w, k[2].h) * 0.5;
    }
    u = fmax(0.0, fmin(1.0, u));
    int i = u < t[1] ? 0 : u < t[2] ? 1 : 2;
    double span = t[i + 1] - t[i], f = (u - t[i]) / span;
    double f2 = f * f, f3 = f2 * f;
    double out[5];
    for (int c = 0; c < 5; c++) {
        const double *p0 = &k[i].x, *p1 = &k[i + 1].x;
        double m[2];
        for (int e = 0; e < 2; e++) {
            int j = i + e;
            if (j == 3) m[e] = 0.0;
            else if (j == 0) m[e] = closing ? 0.0 : ((&k[1].x)[c] - (&k[0].x)[c]) / t[1];
            else m[e] = ((&k[j + 1].x)[c] - (&k[j - 1].x)[c]) / (t[j + 1] - t[j - 1]);
        }
        out[c] = (2 * f3 - 3 * f2 + 1) * p0[c] + (f3 - 2 * f2 + f) * span * m[0]
               + (-2 * f3 + 3 * f2) * p1[c] + (f3 - f2) * span * m[1];
    }
    XCShape s = { out[0], out[1], fmax(1.0, out[2]), fmax(1.0, out[3]), 0.0 };
    s.r = fmax(0.0, fmin(out[4], fmin(s.w, s.h) * 0.5));   // never past a capsule: that draws a lens
    return s;
}

// Where the top of a list card goes on screen: just above its tile's top when it fits below, else its
// bottom a little under the tile's bottom so it grows upwards.
static inline double xcMenuTop(double tileTop, double tileBottom, double cardH, double screenH) {
    const double safeTop = 50.0, safeBottom = screenH - 30.0;
    double top = tileTop - 8.0;
    if (top + cardH > safeBottom) top = tileBottom + 29.0 - cardH;
    return fmax(safeTop, fmin(top, safeBottom - cardH));
}

#endif
