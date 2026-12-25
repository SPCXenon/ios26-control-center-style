// Host tests for common/LGLogic.h. Run by .github/workflows/build.yml before the Theos build:
//   cc -std=c99 -Wall -Wextra -o lg_logic tests/test_logic.c && ./lg_logic
#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <string.h>

#include "../common/LGLogic.h"
#include "../common/XCMorph.h"

static int failures;

static void expectInt(const char *what, int got, int want) {
    if (got == want) return;
    fprintf(stderr, "FAIL %s: got %d, want %d\n", what, got, want);
    failures++;
}

static void expectClose(const char *what, double got, double want, double tolerance) {
    if (fabs(got - want) <= tolerance) return;
    fprintf(stderr, "FAIL %s: got %.4f, want %.4f\n", what, got, want);
    failures++;
}

int main(void) {
    expectClose("clamp low", lgClamp(-1.0, 0.0, 1.0), 0.0, 1e-9);
    expectClose("clamp high", lgClamp(2.0, 0.0, 1.0), 1.0, 1e-9);
    expectClose("clamp inside", lgClamp(0.34, 0.0, 1.0), 0.34, 1e-9);

    expectClose("round2 down", lgRound2(0.3449), 0.34, 1e-9);
    expectClose("round2 up", lgRound2(0.3451), 0.35, 1e-9);
    expectClose("round2 integer", lgRound2(46.0), 46.0, 1e-9);
    expectClose("round2 negative", lgRound2(-0.345), -0.35, 1e-9);

    // The page backdrop test: 0.4.19's 70 % rule, and no answer at all without a window height.
    expectInt("page high at 71%", lgIsPageHigh(710.0, 1000.0), 1);
    expectInt("page high at 70%", lgIsPageHigh(700.0, 1000.0), 0);
    expectInt("tile is not page high", lgIsPageHigh(299.0, 1000.0), 0);
    expectInt("no window height", lgIsPageHigh(500.0, 0.0), 0);

    // The crash-loop ladder: three resprings are user action, four are a loop.
    expectInt("3 starts", lgCrashLoopLevel(3), 0);
    expectInt("4 starts", lgCrashLoopLevel(4), 1);
    expectInt("7 starts", lgCrashLoopLevel(7), 1);
    expectInt("8 starts", lgCrashLoopLevel(8), 2);
    expectInt("100 starts", lgCrashLoopLevel(100), 2);

    // The list card's morph: starts on the tile, ends on the card, never rounder than a capsule.
    XCShape tile = { 94, 312, 142, 64, 32 }, card = { 140, 400, 242, 300, 34 };
    for (int closing = 0; closing < 2; closing++) {
        XCShape a = closing ? card : tile, b = closing ? tile : card;
        expectClose("morph start w", xcMorphAt(a, b, 0.0, closing).w, a.w, 1e-9);
        expectClose("morph end w", xcMorphAt(a, b, 1.0, closing).w, b.w, 1e-9);
        expectClose("morph end h", xcMorphAt(a, b, 1.0, closing).h, b.h, 1e-9);
        for (int i = 0; i <= 100; i++) {
            XCShape m = xcMorphAt(a, b, i / 100.0, closing);
            expectInt("morph radius capped", m.r <= (m.w < m.h ? m.w : m.h) / 2.0 + 1e-9, 1);
        }
    }
    {
        static double pts[XC_GOO_POINTS * 2];
        int lens[XC_GOO_LOOPS];
        XCShape a = { 100, 100, 100, 100, 50 }, far = { 300, 100, 40, 40, 20 }, near = { 172, 100, 40, 40, 20 };
        expectInt("goo far apart is two pieces", xcGooOutline(a, far, 20, pts, lens), 2);
        expectInt("goo apart without blend", xcGooOutline(a, near, 0, pts, lens), 2);
        expectInt("goo joins when near", xcGooOutline(a, near, 30, pts, lens), 1);
        expectInt("goo of one circle", xcGooOutline(a, a, 0, pts, lens), 1);
        double area = 0;
        for (int i = 0; i < lens[0]; i++) {
            int j = (i + 1) % lens[0];
            area += pts[i * 2] * pts[j * 2 + 1] - pts[j * 2] * pts[i * 2 + 1];
        }
        expectClose("goo circle area", fabs(area) / 2.0, 7854.0, 80.0);
        XCShape tail; double k;
        expectInt("no neck once open", xcGooAt(near, a, a, 1.0, 0, &tail, &k), 0);
        expectInt("neck while opening", xcGooAt(near, a, a, 0.3, 0, &tail, &k), 1);
    }
    expectClose("menu below its tile top", xcMenuTop(200, 264, 200, 812), 192, 1e-9);
    expectClose("menu grows upwards", xcMenuTop(600, 664, 300, 812), 393, 1e-9);
    expectClose("menu stays on screen", xcMenuTop(100, 164, 760, 812), 50, 1e-9);

    if (failures) {
        fprintf(stderr, "logic: %d check(s) failed\n", failures);
        return 1;
    }
    puts("logic: all checks passed");
    return 0;
}
