// The liquid shape a Wi-Fi / Bluetooth list card goes through between its tile and itself. One shape
// throughout, always with round corners; see xcMorphAt.
#ifndef XC_MORPH_H
#define XC_MORPH_H
#include <math.h>

// centre, size, corner radius, and roundness: 0 = that radius, 1 = the corners meet as an ellipse
typedef struct { double x, y, w, h, r, q; } XCShape;

#define XC_MORPH_OPEN_TIME  0.55
#define XC_MORPH_CLOSE_TIME 0.60

static inline double xcMix(double a, double b, double f) { return a + (b - a) * f; }

// eased 0...1, clamped: the fades
static inline double xcSmooth(double f) {
    f = fmax(0.0, fmin(1.0, f));
    return f * f * (3.0 - 2.0 * f);
}

// the elliptical corner a shape is drawn with
static inline void xcCorner(XCShape s, double *rx, double *ry) {
    double r = fmax(0.0, fmin(s.r, fmin(s.w, s.h) * 0.5)), q = fmax(0.0, fmin(1.0, s.q));
    *rx = xcMix(r, s.w * 0.5, q);
    *ry = xcMix(r, s.h * 0.5, q);
}

// A shape on the way from `a` to `b`: the centre `p` of the way, with its own size and corner radius.
static inline XCShape xcKey(XCShape a, XCShape b, double p, double w, double h, double r) {
    XCShape s = { xcMix(a.x, b.x, p), xcMix(a.y, b.y, p), w, h, fmin(r, fmin(w, h) * 0.5), 0.0 };
    return s;
}

// The shape at progress u (0...1) on the way from `a` to `b`: a smooth curve through the keys, after the
// slow-motion reference. Opening, the tile pinches into a drop, stretches into a tall pill that lags in
// width, then fills out. Closing, the card holds while its list fades, narrows to a pill and drops back.
static inline XCShape xcMorphAt(XCShape a, XCShape b, double u, int closing) {
    enum { MAXK = 6, C = 6 };
    XCShape k[MAXK];
    double t[MAXK];
    int n = 0;
    b.q = 0.0;
    t[n] = 0.0; k[n++] = a;
    if (!closing) {
        double d = fmin(a.w, a.h), w, h;   // the tile's short side
        t[n] = 0.14; k[n++] = xcKey(a, b, 0.08, d * 1.20, d * 1.05, d);
        w = xcMix(d, b.w, 0.24); h = xcMix(d, b.h, 0.62);
        t[n] = 0.34; k[n++] = xcKey(a, b, 0.42, w, h, w);
        w = xcMix(d, b.w, 0.68); h = xcMix(d, b.h, 0.93);
        t[n] = 0.55; k[n++] = xcKey(a, b, 0.80, w, h, w * 0.40);
        t[n] = 0.76; k[n++] = xcKey(a, b, 0.98, b.w * 0.985, b.h * 1.012, b.r * 1.45);
    } else {
        double d = fmin(b.w, b.h), w, h;
        t[n] = 0.22; k[n++] = xcKey(a, b, 0.05, a.w * 0.96, a.h * 0.985, a.r * 1.25);
        w = xcMix(d, a.w, 0.40); h = xcMix(d, a.h, 0.66);
        t[n] = 0.48; k[n++] = xcKey(a, b, 0.42, w, h, w);
        t[n] = 0.72; k[n++] = xcKey(a, b, 0.84, d * 1.05, d * 1.22, d);
        t[n] = 0.88; k[n++] = xcKey(a, b, 1.00, b.w * 0.82, d, d);
    }
    t[n] = 1.0; k[n++] = b;
    u = fmax(0.0, fmin(1.0, u));
    int i = 0;
    while (i < n - 2 && u >= t[i + 1]) i++;
    double span = t[i + 1] - t[i], f = (u - t[i]) / span;
    double f2 = f * f, f3 = f2 * f;
    double out[C];
    for (int c = 0; c < C; c++) {
        const double *p0 = &k[i].x, *p1 = &k[i + 1].x;
        double m[2];
        for (int e = 0; e < 2; e++) {
            int j = i + e;
            if (j == 0 || j == n - 1) m[e] = 0.0;
            else m[e] = ((&k[j + 1].x)[c] - (&k[j - 1].x)[c]) / (t[j + 1] - t[j - 1]);
        }
        out[c] = (2 * f3 - 3 * f2 + 1) * p0[c] + (f3 - 2 * f2 + f) * span * m[0]
               + (-2 * f3 + 3 * f2) * p1[c] + (f3 - f2) * span * m[1];
    }
    XCShape s = { out[0], out[1], fmax(1.0, out[2]), fmax(1.0, out[3]), 0.0, fmax(0.0, fmin(1.0, out[5])) };
    s.r = fmax(0.0, fmin(out[4], fmin(s.w, s.h) * 0.5));
    return s;
}

// How much of the liquid tie to the tile there is at progress u: it holds while the drop pulls away and
// snaps before the card has formed; on the way back it forms late and the tile swallows the drop.
static inline double xcTail(double u, int closing) {
    if (!closing) return 1.0 - xcSmooth((u - 0.22) / 0.34);
    return xcSmooth((u - 0.42) / 0.22) * (1.0 - xcSmooth((u - 0.90) / 0.10));
}

// The neck between the drop on the tile (centre ax,ay radius ar) and the round end of the blob (bx,by,br):
// pts = a1, control, b1, b2, control, a2; two quadratic curves pinched in the middle. 0 = nothing to tie.
static inline int xcNeck(double ax, double ay, double ar, double bx, double by, double br, double tail, double pts[12]) {
    double dx = bx - ax, dy = by - ay, d = sqrt(dx * dx + dy * dy);
    if (d < 1.0 || ar < 1.0 || br < 1.0 || tail <= 0.02) return 0;
    double nx = -dy / d, ny = dx / d, mx = (ax + bx) * 0.5, my = (ay + by) * 0.5;
    double waist = fmin(ar, br) * 0.9 * tail * fmin(1.0, (ar + br) / d);
    double p[12] = { ax + nx * ar, ay + ny * ar, mx + nx * waist, my + ny * waist, bx + nx * br, by + ny * br,
                     bx - nx * br, by - ny * br, mx - nx * waist, my - ny * waist, ax - nx * ar, ay - ny * ar };
    for (int i = 0; i < 12; i++) pts[i] = p[i];
    return 1;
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
