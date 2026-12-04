// Checks the MetalFX output size. Run: tools/tests/run.sh
#include <stdio.h>
#include "../../shims/AppKit/UpscaleSize.h"

static int failures;

static void Expect(const char *name, CGSize got, double w, double h)
{
    if (got.width == w && got.height == h) { printf("ok    %s\n", name); return; }
    printf("FAIL  %s: got %.0fx%.0f, expected %.0fx%.0f\n", name, got.width, got.height, w, h);
    failures++;
}

int main(void)
{
    // Unfolded iPhone Duo in landscape: 951x669 pt at 3x, game at 2x.
    Expect("landscape layer, landscape game",
           HadesUpscaleOutputSize(CGSizeMake(1902, 1338), CGSizeMake(951, 669), 3, 2), 2853, 2007);
    Expect("no layout yet: scale the game's size",
           HadesUpscaleOutputSize(CGSizeMake(1902, 1338), CGSizeZero, 3, 2), 2853, 2007);
    // Rotating back from portrait: the game asks for landscape while the layer still has its portrait bounds.
    Expect("portrait layer still rotating, landscape game",
           HadesUpscaleOutputSize(CGSizeMake(1902, 1338), CGSizeMake(669, 951), 3, 2), 2853, 2007);
    Expect("landscape layer still rotating, portrait game",
           HadesUpscaleOutputSize(CGSizeMake(1338, 1902), CGSizeMake(951, 669), 3, 2), 2007, 2853);
    // Unfolding: the game asks for the inner screen's size while the layer still has the outer screen's bounds.
    Expect("outer-screen layer still resizing, inner-screen game",
           HadesUpscaleOutputSize(CGSizeMake(1902, 1338), CGSizeMake(678, 466), 3, 2), 2853, 2007);
    Expect("inner-screen layer still resizing, outer-screen game",
           HadesUpscaleOutputSize(CGSizeMake(1356, 932), CGSizeMake(951, 669), 3, 2), 2034, 1398);
    // The game rounds its size to even pixels; the layer's exact size wins when they agree.
    Expect("game size a few pixels off the layer",
           HadesUpscaleOutputSize(CGSizeMake(1352, 932), CGSizeMake(678, 466), 3, 2), 2034, 1398);
    return failures ? 1 : 0;
}
