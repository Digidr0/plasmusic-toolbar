import QtQuick

// Renders the album cover as ASCII / block / dot art, or as pixel squares.
//
// Pipeline (per cell):
//   cover pixel -> [desaturate] -> [blend with tint] -> cell colour
//   cell luminance -> glyph index
//
// The overlay colour is therefore applied BEFORE the ASCII conversion, so every
// glyph is painted in the recoloured tone of its own spot in the artwork. That
// is the "colour per cell" mode.
//
// Sampling and drawing both happen on one Canvas: the image is first drawn
// downscaled to columns x rows, read back with getImageData, and the glyphs are
// then painted on top. Canvas.loadImage() is used because Qt 6 has no
// CanvasImage type any more (QML's Canvas draws from a URL instead).
Item {
    id: root

    // --- inputs -------------------------------------------------------------
    property var imageSource
    property string placeholderSource

    property bool asciiEnabled: false
    property int columns: 48
    property int charset: 0            // 0 ascii, 1 blocks, 2 dots, 3 pixel squares
    property string fontFamily: "DejaVu Sans Mono"
    property bool invert: false

    // Corner rounding. `cornerRadius` reuses the regular cover's radius slider
    // but counts whole blocks here, so the mask cuts along the character grid.
    property bool rounded: false
    property int cornerRadius: 0

    // Colour pipeline, mirroring RecolorCover.
    property bool recolorEnabled: false
    property int monochromeAmount: 100
    property color tintColor: "#ffffff"
    property int blendMode: 0          // 0 color, 1 multiply, 2 soft light
    property int tintAmount: 100       // 0 = monochrome only, 100 = full tint

    // Cell height / cell width ratio. Glyph ink in a monospace face is about
    // 0.73 em tall against a 0.6 em advance, so ~1.2 keeps cells square-ish.
    property real cellAspect: 1.2

    readonly property bool _ready: imgStatus === Image.Ready
    readonly property bool _hasSource: imageSource !== undefined && imageSource !== null
                                     && String(imageSource).length > 0
    readonly property bool _failed: imgStatus === Image.Error

    // Keep the artwork's intrinsic size so Full.qml can derive the aspect
    // ratio from this item, exactly like it did from ImageWithPlaceholder.
    implicitWidth: _probe.implicitWidth
    implicitHeight: _probe.implicitHeight

    property int imgStatus: Image.Null
    property string _loadUrl: ""

    // --- charsets -----------------------------------------------------------
    readonly property var _ramps: [
        [" ", ".", ":", "-", "=", "+", "*", "#", "%", "@"],
        [" ", "\u2591", "\u2592", "\u2593", "\u2588"],
        [" ", "\u00b7", "\u2022", "\u25cf", "\u25c9"],
        []                              // pixel squares: drawn with fillRect
    ]

    // --- helpers ------------------------------------------------------------
    function _clamp(v) { return v < 0 ? 0 : (v > 255 ? 255 : v); }

    function _luminance(r, g, b) {
        return 0.2126 * r + 0.7152 * g + 0.0722 * b;
    }

    function _rgbToHsl(r, g, b) {
        r /= 255; g /= 255; b /= 255;
        var max = Math.max(r, g, b), min = Math.min(r, g, b);
        var h = 0, s = 0, l = (max + min) / 2;
        if (max !== min) {
            var d = max - min;
            s = l > 0.5 ? d / (2 - max - min) : d / (max + min);
            if (max === r) h = ((g - b) / d + (g < b ? 6 : 0)) / 6;
            else if (max === g) h = ((b - r) / d + 2) / 6;
            else h = ((r - g) / d + 4) / 6;
        }
        return { h: h, s: s, l: l };
    }

    function _hslToRgb(h, s, l) {
        if (s === 0) {
            var v = Math.round(l * 255);
            return [v, v, v];
        }
        function hue(p, q, t) {
            if (t < 0) t += 1;
            if (t > 1) t -= 1;
            if (t < 1 / 6) return p + (q - p) * 6 * t;
            if (t < 1 / 2) return q;
            if (t < 2 / 3) return p + (q - p) * (2 / 3 - t) * 6;
            return p;
        }
        var q = l < 0.5 ? l * (1 + s) : l + s - l * s;
        var p = 2 * l - q;
        return [
            Math.round(hue(p, q, h + 1 / 3) * 255),
            Math.round(hue(p, q, h) * 255),
            Math.round(hue(p, q, h - 1 / 3) * 255)
        ];
    }

    // Applies the user's colour pipeline to one sampled pixel: monochrome first,
    // then the tint blend, and finally the tint is mixed in by `tintAmount`.
    // With the amount at 0 the pixel keeps exactly the monochrome result.
    function _shade(r, g, b) {
        if (!root.recolorEnabled)
            return [r, g, b];

        // 1. monochrome (also the blend's base)
        var amt = root.monochromeAmount / 100;
        if (amt > 0) {
            var l = _luminance(r, g, b);
            r = r + (l - r) * amt;
            g = g + (l - g) * amt;
            b = b + (l - b) * amt;
        }

        var strength = Math.max(0, Math.min(100, root.tintAmount)) / 100;
        if (strength === 0)
            return [r, g, b];

        var tinted = _tint(r, g, b);

        // 2. cross-fade from the monochrome base to the full tint
        if (strength >= 1)
            return tinted;
        return [
            r + (tinted[0] - r) * strength,
            g + (tinted[1] - g) * strength,
            b + (tinted[2] - b) * strength
        ];
    }

    // Pixel-art corner rounding, in cell units. A block is dropped when its
    // centre lies outside the quarter-circle that rounds the nearest corner:
    //
    //     (x - cx)² + (y - cy)² > (r - 0.5)²   ->  drop
    //
    // x/y are block centres (block index + 0.5); cx/cy are the corner-circle
    // centres, `r` blocks in from both edges, so each circle is a quarter arc
    // that rounds its corner. The 0.5 term compensates for testing block
    // centres instead of block corners, which keeps the arc pixel-crisp
    // instead of leaving ragged edges. The radius never exceeds half the grid,
    // so the four circles cannot overlap and the mask stays symmetric.
    function _outsideCorner(x, y, cx, cy, r) {
        var dx = x - cx;
        var dy = y - cy;
        var limit = r - 0.5;
        return dx * dx + dy * dy > limit * limit;
    }

    // Returns true when the block at (col, row) survives the rounding mask.
    function _keepCell(col, row, cols, rows, r) {
        if (!(r > 0))
            return true;

        var x = col + 0.5;
        var y = row + 0.5;
        var cut = false;

        if (x < r && y < r)
            cut = _outsideCorner(x, y, r, r, r);                        // top-left
        else if (x > cols - r && y < r)
            cut = _outsideCorner(x, y, cols - r, r, r);                 // top-right
        else if (x < r && y > rows - r)
            cut = _outsideCorner(x, y, r, rows - r, r);                 // bottom-left
        else if (x > cols - r && y > rows - r)
            cut = _outsideCorner(x, y, cols - r, rows - r, r);          // bottom-right

        return !cut;
    }

    // Blend of the tint colour over one pixel, without the intensity applied.
    function _tint(r, g, b) {
        var tr = root.tintColor.r * 255;
        var tg = root.tintColor.g * 255;
        var tb = root.tintColor.b * 255;

        if (root.blendMode === 0) {
            // color: tint hue + saturation, artwork lightness
            var src = _rgbToHsl(r, g, b);
            var tint = _rgbToHsl(tr, tg, tb);
            return _hslToRgb(tint.h, tint.s, src.l);
        }
        if (root.blendMode === 1) {
            // multiply
            return [
                _clamp(r * tr / 255), _clamp(g * tg / 255), _clamp(b * tb / 255)
            ];
        }
        // soft light (W3C)
        function sl(cb, cs) {
            cb /= 255; cs /= 255;
            var r = cs < 0.5
                ? cb - (1 - 2 * cs) * cb * (1 - cb)
                : cb + (2 * cs - 1) * (Math.sqrt(cb) - cb);
            return _clamp(r * 255);
        }
        return [sl(r, tr), sl(g, tg), sl(b, tb)];
    }

    // --- hidden probe: intrinsic size + load status -------------------------
    Image {
        id: _probe
        visible: false
        source: root.imageSource
        asynchronous: true
        onStatusChanged: root.imgStatus = status
    }

    // Plain artwork / placeholder. Shown only when ASCII is off or the artwork is
    // definitively missing; while a new track loads, the canvas keeps showing the
    // previous artwork instead of a flashing placeholder.
    ImageWithPlaceholder {
        id: _plain
        anchors.fill: parent
        visible: !root.asciiEnabled || !root._hasSource
                 || (root._failed && !_canvas._loaded)
        placeholderSource: root.placeholderSource
        imageSource: root.imageSource
        fillMode: Image.PreserveAspectFit
    }

    // --- the ASCII canvas ---------------------------------------------------
    Canvas {
        id: _canvas
        anchors.fill: parent

        // Stay mounted whenever ASCII mode is on: Canvas.loadImage() only works
        // while the item has a render context (`available`), and `available`
        // itself is only set once the canvas would be painted.
        visible: root.asciiEnabled

        property bool _loaded: false
        // True while the current URL still has to be fetched. Cleared as soon
        // as a paint with the real image has been done.
        property bool _pending: false
        // URL the canvas wants to show (may differ from _loadUrl while a new
        // track is being loaded).
        property string _targetUrl: ""
        // Give up after ~5 s of failed fetches instead of polling forever.
        property int _tries: 0

        onAvailableChanged: _tryLoad()
        onWidthChanged: requestPaint()
        onHeightChanged: requestPaint()

        function _url() {
            return root.imageSource ? String(root.imageSource) : "";
        }

        // Request a (re)load; the work itself waits for `available` and for the
        // probe image to reach Image.Ready.
        function _schedule() {
            _pending = true;
            _tryLoad();
        }

        function _tryLoad() {
            if (!available || !root.asciiEnabled)
                return;

            var u = _url();
            if (!u || !root._ready)
                return;                     // wait for onImgStatusChanged

            if (u === _targetUrl && _loaded && !_pending) {
                requestPaint();
                return;
            }

            // A different track started loading. Keep the previous artwork on
            // screen until the new bitmap is in hand, so the cover does not
            // flash empty between tracks; the swap happens in _finishLoad().
            if (u !== _targetUrl) {
                _targetUrl = u;
                _pending = true;
                _tries = 0;
            }

            if (isImageLoaded(u) && !isImageError(u)) {
                // The image is already in Qt's shared image cache (the probe
                // Image loaded the very same URL), in which case loadImage()
                // never emits imageLoaded(). Adopt it straight away.
                _finishLoad(u);
                return;
            }

            // Stop polling if the artwork simply cannot be fetched (broken URL,
            // vanished temp file): 120 ms * 40 = ~5 s.
            if (++_tries > 40) {
                _pending = false;
                return;
            }

            loadImage(u);
            // loadImage() only starts the fetch during a paint pass, so an
            // explicit repaint is required when called outside one.
            requestPaint();
        }

        function _finishLoad(u) {
            if (u !== _targetUrl)
                return;
            _pending = false;
            _tries = 0;
            root._loadUrl = u;
            _loaded = true;
            requestPaint();
        }

        // Canvas.loadImage() silently drops its work when called outside a paint
        // pass, and it never reports a cache hit. Poll while a load is pending so
        // a track change always settles, even without the imageLoaded signal.
        Timer {
            interval: 120
            repeat: true
            running: _canvas._pending && _canvas.available && root.asciiEnabled && root._ready
            onTriggered: _canvas._tryLoad()
        }

        Connections {
            target: root
            function onImageSourceChanged() { _canvas._schedule() }
            function onImgStatusChanged() { _canvas._schedule() }
            function onAsciiEnabledChanged() { _canvas._schedule() }
            function onColumnsChanged() { _canvas._schedule() }
            function onCharsetChanged() { _canvas.requestPaint() }
            function onInvertChanged() { _canvas.requestPaint() }
            function onFontFamilyChanged() { _canvas.requestPaint() }
            function onMonochromeAmountChanged() { _canvas.requestPaint() }
            function onTintColorChanged() { _canvas.requestPaint() }
            function onBlendModeChanged() { _canvas.requestPaint() }
            function onTintAmountChanged() { _canvas.requestPaint() }
            function onRecolorEnabledChanged() { _canvas.requestPaint() }
            function onRoundedChanged() { _canvas.requestPaint() }
            function onCornerRadiusChanged() { _canvas.requestPaint() }
        }

        Component.onCompleted: _schedule()

        onImageLoaded: {
            // The signal does not say which URL finished; only adopt it if the
            // file we are waiting for is the one now available.
            if (_canvas._targetUrl && _canvas.isImageLoaded(_canvas._targetUrl))
                _canvas._finishLoad(_canvas._targetUrl)
        }

        onPaint: {
            var ctx = getContext("2d");
            ctx.clearRect(0, 0, width, height);

            if (!_loaded || width <= 0 || height <= 0)
                return;

            var u = root._loadUrl;
            var cols = Math.max(2, Math.round(root.columns));
            var aspect = Math.max(0.5, root.cellAspect);

            // Cell geometry. A character cell in a monospace face is about
            // twice as tall as it is wide, so the cell height is the column
            // width times `cellAspect`. The glyph is sized so its advance
            // fills the cell width (DejaVu-style advance is ~0.6 em).
            var cellW = width / cols;
            var cellH = Math.max(1, cellW * aspect);
            var fontPx = Math.max(2, Math.round(cellW / 0.6));
            var rows = Math.max(2, Math.round(height / cellH));

            // Corner rounding: the rounding slider is reused as the radius in whole
            // blocks, so it grows smoothly from a nibbled corner to a full arc.
            // Never ask for more than half the grid, otherwise the four corner
            // circles would overlap and erase the whole artwork.
            var radiusCells = 0;
            if (root.rounded && root.cornerRadius > 0)
                radiusCells = Math.min(root.cornerRadius, Math.min(cols, rows) / 2);

            // 1. Downsample the artwork into a cols x rows bitmap and read it.
            ctx.save();
            ctx.imageSmoothingEnabled = true;

            var sampW = cols, sampH = rows;
            ctx.drawImage(u, 0, 0, sampW, sampH);
            var data;
            try {
                data = ctx.getImageData(0, 0, sampW, sampH).data;
            } catch (e) {
                ctx.restore();
                return;
            }
            ctx.restore();

            // 2. Paint glyphs.
            var ramp = root._ramps[Math.min(root.charset, root._ramps.length - 1)];
            var useSquares = (root.charset === 3) || (ramp.length === 0);

            ctx.save();
            ctx.clearRect(0, 0, width, height);
            ctx.textAlign = "center";
            ctx.textBaseline = "middle";
            ctx.font = fontPx + "px \"" + root.fontFamily + "\"";

            for (var y = 0; y < sampH; y++) {
                for (var x = 0; x < sampW; x++) {
                    if (!root._keepCell(x, y, sampW, sampH, radiusCells))
                        continue;

                    var i = (y * sampW + x) * 4;
                    if (data[i + 3] < 8)
                        continue;

                    var rgb = root._shade(data[i], data[i + 1], data[i + 2]);
                    var lum = root._luminance(rgb[0], rgb[1], rgb[2]) / 255;
                    var level = root.invert ? 1 - lum : lum;
                    var col = "rgb(" + (rgb[0] | 0) + "," + (rgb[1] | 0) + "," + (rgb[2] | 0) + ")";

                    var px = x * cellW;
                    var py = y * cellH;

                    if (useSquares) {
                        // Pixel squares with a gap, size follows brightness.
                        var side = Math.max(1, Math.round(Math.min(cellW, cellH) * (0.45 + 0.55 * level)));
                        ctx.fillStyle = col;
                        ctx.fillRect(px + (cellW - side) / 2,
                                     py + (cellH - side) / 2,
                                     side, side);
                        continue;
                    }

                    var glyph = ramp[Math.round(level * (ramp.length - 1))];
                    if (glyph === " ")
                        continue;
                    ctx.fillStyle = col;
                    ctx.fillText(glyph, px + cellW / 2, py + cellH / 2);
                }
            }
            ctx.restore();
        }
    }
}
