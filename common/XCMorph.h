// The liquid shape a Wi-Fi / Bluetooth list card goes through between its tile and itself, after the
// iOS 27 frame-by-frame references: out of the tile as a droplet (a tall capsule, or a round blob for a
// short card), a small overshoot, then the card; back in through a capsule and a slight squeeze.
#ifndef XC_MORPH_H
#define XC_MORPH_H
#include <math.h>

typedef struct { double x, y, w, h, r; } XCShape;   // centre, size, corner radius

#define XC_MORPH_OPEN_TIME  0.40
#define XC_MORPH_CLOSE_TIME 0.32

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

// ---- the liquid neck: the card and its tile are one surface while they are close (iOS 27 recording) ----
#define XC_GOO_GRID   128
#define XC_GOO_POINTS 2048
#define XC_GOO_LOOPS  8

static inline double xcSmooth(double x) { x = fmax(0.0, fmin(1.0, x)); return x * x * (3.0 - 2.0 * x); }

// signed distance from a point to a rounded box: negative inside
static inline double xcSdf(XCShape s, double px, double py) {
    double r = fmax(0.0, fmin(s.r, fmin(s.w, s.h) * 0.5));
    double qx = fabs(px - s.x) - (s.w * 0.5 - r), qy = fabs(py - s.y) - (s.h * 0.5 - r);
    double ox = fmax(qx, 0.0), oy = fmax(qy, 0.0);
    return sqrt(ox * ox + oy * oy) + fmin(fmax(qx, qy), 0.0) - r;
}

static inline double xcSmin(double a, double b, double k) {
    if (k <= 0.0) return fmin(a, b);
    double h = fmax(k - fabs(a - b), 0.0) / k;
    return fmin(a, b) - h * h * k * 0.25;
}

// The piece that stays joined to the tile at progress u, and how strongly the two flow together (*k).
// Returns 0 once (or before) the card is a plain rounded box.
static inline int xcGooAt(XCShape from, XCShape to, XCShape card, double u, int closing, XCShape *tail, double *k) {
    XCShape tile = closing ? to : from;
    double scale, move = 0.0;
    if (!closing) {
        if (u >= 0.72) return 0;
        move = xcSmooth(u / 0.72);
        scale = 1.0 - 0.75 * move;
        *k = 34.0 * (1.0 - u / 0.75);
    } else {
        if (u <= 0.15 || u >= 1.0) return 0;
        scale = 0.1 + 0.9 * xcSmooth((u - 0.15) / 0.6);
        *k = 34.0 * (1.0 - xcSmooth((u - 0.65) / 0.35));
    }
    XCShape t = { xcMix(tile.x, card.x, move), xcMix(tile.y, card.y, move), tile.w * scale, tile.h * scale, tile.r * scale };
    *tail = t;
    return 1;
}

// Outline of the two shapes flowed together (marching squares): closed loops, x,y pairs in pts, their
// lengths in lens. Returns the number of loops.
static inline int xcGooOutline(XCShape a, XCShape b, double k, double *pts, int *lens) {
    enum { N = XC_GOO_GRID, E = N * N * 2 };
    static double v[N * N];
    static int next[E];
    double x0 = fmin(a.x - a.w / 2, b.x - b.w / 2), y0 = fmin(a.y - a.h / 2, b.y - b.h / 2);
    double x1 = fmax(a.x + a.w / 2, b.x + b.w / 2), y1 = fmax(a.y + a.h / 2, b.y + b.h / 2);
    double pad = fmax(0.0, k) * 0.25 + 2.0;
    x0 -= pad; y0 -= pad; x1 += pad; y1 += pad;
    double cell = fmax(4.0, fmax(x1 - x0, y1 - y0) / (N - 3));
    int nx = (int)ceil((x1 - x0) / cell) + 1, ny = (int)ceil((y1 - y0) / cell) + 1;
    if (nx > N) nx = N;
    if (ny > N) ny = N;
    for (int j = 0; j < ny; j++)
        for (int i = 0; i < nx; i++) {
            double px = x0 + i * cell, py = y0 + j * cell;
            v[j * N + i] = xcSmin(xcSdf(a, px, py), xcSdf(b, px, py), k);
        }
    for (int i = 0; i < E; i++) next[i] = -1;
    for (int j = 0; j + 1 < ny; j++)
        for (int i = 0; i + 1 < nx; i++) {
            int in[4] = { v[j * N + i] < 0, v[j * N + i + 1] < 0, v[(j + 1) * N + i + 1] < 0, v[(j + 1) * N + i] < 0 };
            // the cell's sides clockwise; an even id is a side along x, an odd one along y
            int id[4] = { (j * N + i) * 2, (j * N + i + 1) * 2 + 1, ((j + 1) * N + i) * 2, (j * N + i) * 2 + 1 };
            for (int s = 0; s < 4; s++) {
                if (!(in[s] && !in[(s + 1) & 3])) continue;   // leaving the shape here
                for (int back = 1; back < 4; back++) {          // ... joined to where it was entered
                    int t = (s - back) & 3;
                    if (!in[t] && in[(t + 1) & 3]) { next[id[s]] = id[t]; break; }
                }
            }
        }
    int loops = 0, n = 0;
    for (int start = 0; start < E && loops < XC_GOO_LOOPS; start++) {
        if (next[start] < 0) continue;
        int len = 0, e = start;
        while (e >= 0 && next[e] >= 0 && n < XC_GOO_POINTS) {
            int node = e / 2, i = node % N, j = node / N, other = (e & 1) ? node + N : node + 1;
            double f = v[node] / (v[node] - v[other]);
            pts[n * 2] = x0 + (i + ((e & 1) ? 0.0 : f)) * cell;
            pts[n * 2 + 1] = y0 + (j + ((e & 1) ? f : 0.0)) * cell;
            n++; len++;
            int to = next[e];
            next[e] = -1;
            e = to;
        }
        if (len > 2) lens[loops++] = len; else n -= len;
    }
    return loops;
}

#endif
