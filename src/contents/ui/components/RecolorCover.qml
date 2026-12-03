import QtQuick
import Qt5Compat.GraphicalEffects

// Album-cover recolouring for the desktop (full) view.
//
// Two independent stages:
//   1. monochrome  – desaturate the artwork from 0 % (original) to 100 % (grey).
//   2. tint        – blend a chosen colour over it with one of three modes.
//
// Qt5Compat's Blend has no "overlay" mode, so the available modes are:
//   * Color      – recolours the artwork to the chosen hue while keeping its
//                  luminance/shading (the "paint it one colour" look).
//   * Multiply   – darkens and tints; a solid-looking monochrome tone.
//   * Soft Light – a gentle tone that keeps most of the original shading.
//
// The source images follow the documented GraphicalEffects pattern of keeping
// the effect inputs `visible: false`; ShaderEffectSource still renders them.
Item {
    id: root

    property var imageSource
    property string placeholderSource
    property int fillMode: Image.PreserveAspectFit

    property bool recolorEnabled: false
    property int monochromeAmount: 100          // stage 1: 0–100 %
    property color tintColor: "#ffffff"          // stage 2: colour
    property int blendMode: 0                     // stage 2: index into modes
    property int tintAmount: 100                  // stage 2: 0–100 % strength

    // Blend.mode strings, in the order exposed by the config UI.
    readonly property var blendModes: ["color", "multiply", "softlight"]

    // Forward the artwork's intrinsic size so the parent can size itself to the
    // image's aspect ratio (thumbnailContainer.imageRatio).
    implicitWidth: sourceImage.implicitWidth
    implicitHeight: sourceImage.implicitHeight

    // Mirrors ImageWithPlaceholder: fall back to the placeholder on error.
    property bool _loadFailed: false

    signal imageReady()

    // --- Direct (unprocessed) artwork, shown when recolouring is off --------
    ImageWithPlaceholder {
        id: sourceImage
        anchors.fill: parent
        visible: !root.recolorEnabled
        fillMode: root.fillMode
        placeholderSource: root.placeholderSource
        imageSource: root.imageSource
        onStatusChanged: {
            if (status === Image.Error) {
                root._loadFailed = true
            } else if (status === Image.Ready) {
                root.imageReady()
            }
        }
    }

    // --- Hidden input used by the effect chain -----------------------------
    ImageWithPlaceholder {
        id: effectInput
        anchors.fill: parent
        visible: false
        fillMode: root.fillMode
        placeholderSource: root.placeholderSource
        imageSource: root.imageSource
        onStatusChanged: {
            if (status === Image.Error) {
                root._loadFailed = true
            }
        }
    }

    // --- Stage 1: monochrome ------------------------------------------------
    Desaturate {
        id: monochrome
        anchors.fill: parent
        visible: false
        source: effectInput
        desaturation: root.monochromeAmount / 100
    }

    // Opaque snapshot of stage 1 so Blend composites it correctly. It is also
    // the visible base layer: the tint is drawn on top with `tintAmount`
    // opacity, so intensity 0 shows the artwork exactly as the monochrome
    // stage left it.
    ShaderEffectSource {
        id: stage1
        anchors.fill: parent
        visible: root.recolorEnabled
        sourceItem: monochrome
        hideSource: true
        live: true
        mipmap: true
        smooth: true
    }

    // --- Stage 2: tint ------------------------------------------------------
    // A fully opaque colour rectangle used as the Blend foreground.
    Rectangle {
        id: tintRect
        anchors.fill: parent
        visible: false
        color: root.tintColor
    }

    ShaderEffectSource {
        id: tintSource
        anchors.fill: parent
        visible: false
        sourceItem: tintRect
        hideSource: true
        live: true
    }

    Blend {
        id: tintBlend
        anchors.fill: parent
        visible: false
        source: stage1
        foregroundSource: tintSource
        mode: root.blendModes[root.blendMode]
    }

    // --- Final visible result ----------------------------------------------
    // The monochrome base (stage1) is already on screen; this layer adds the
    // tint on top with `tintAmount` opacity, which makes the intensity slider
    // a plain cross-fade between "just monochrome" and "full tint".
    ShaderEffectSource {
        anchors.fill: parent
        visible: root.recolorEnabled && root.tintAmount > 0
        opacity: Math.max(0, Math.min(100, root.tintAmount)) / 100
        sourceItem: tintBlend
        hideSource: true
        live: true
        mipmap: true
        smooth: true
    }
}
