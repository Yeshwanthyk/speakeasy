# Rings

Paints the rings that spread from the talking mouth on the "Draw while you talk" poster. The page draws everything else.

`paint(width, height, x, y, freq, phase, cut, ink, unit)` fills an RGBA image at address 0:

1. Each pixel's position is multiplied by `unit`, so `x`, `y` and `freq` are in poster units whatever the image size.
2. Its distance from `(x, y)` is bent by two zigzags. That is what makes the rings look cut with scissors.
3. The distance times `freq`, minus `phase`, says where the pixel falls within a ring. Raising `phase` moves the rings outward.
4. `cut` sets how thick the rings are: 0.5 paints nothing, 0 paints everything. Edges are softened over one pixel.
5. The color is `ink`, given as `0x00BBGGRR`. Only the alpha changes between pixels.

The width must be a multiple of 4. The width is limited to 1020 and the height to 2047, so an image always fits the 8 MB of memory.

`rings.hex` is the source. `public/index.html` carries the packed module as base64.
