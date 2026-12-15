#Requires AutoHotkey v2.0
#SingleInstance Force
Persistent(true)

; ============================================================================
;   FISCH ULTIMATE v4.0 (AHK v2)
;   Unified Engine: Fast GDI BitBlt Capture + Velocity PD Controller
;                   + Humanizer & Stealth Engine + Modern Dark GUI
; ============================================================================

CoordMode "Pixel", "Screen"
CoordMode "Mouse", "Screen"
CoordMode "ToolTip", "Screen"
SetMouseDelay -1
SetKeyDelay -1

; High-precision timer frequency
global QpcFreq := 0
DllCall("QueryPerformanceFrequency", "Int64*", &QpcFreq)
if (!QpcFreq)
    QpcFreq := 10000000

; Ensure high timer resolution (1 ms) while script runs
DllCall("winmm\timeBeginPeriod", "UInt", 1)

; ============================================================================
;   GLOBAL STATE & CONFIG
; ============================================================================
global ConfigFile := A_ScriptDir "\config.ini"
global LogFile := A_ScriptDir "\debug.log"
global AppVersion := "4.2.0"
global UpdateManifestUrl := "https://raw.githubusercontent.com/Frozen-starTony/fisch-ultimate/main/version.json"
global IsRunning := false
global IsMouseHeld := false
global ForceAbortReel := false

global FishCount := 0
global SessionStart := 0
global LastAntiAFK := A_TickCount
global NextBreakAt := 18
global CurrentFps := 0
global CurrentState := "ОЖИДАНИЕ"
global LogLines := []
global CachedTrackRow := -1
global CachedBg := 0
global InReelMinigame := false

; Default Configuration
global Cfg := Map(
    "ShakeMode", 2,          ; 1=Auto Visual, 2=Navigation (\+Enter, works on snow & No-Shake), 3=Visual Click, 4=Force No-Shake
    "RodPreset", 1,          ; 1=Balanced, 2=Bosses, 3=LowCtrl, 4=HighCtrl
    "BarTheme", 1,           ; 1=Auto Universal (Any Rod), 2=Standard, 3=Dark/Symphony, 4=Astralius/Destiny, 5=Custom
    "StealthMode", 1,        ; 1=Stealth/Legit, 2=Fast/Private
    "CastMs", 810,           ; Base cast hold duration (ms)
    "BiteTimeoutSec", 22,    ; Failsafe timeout waiting for bite (sec)
    "BreakEvery", 18,        ; Average fish count between breaks (0=off)
    "EnableBreaks", 1,
    "EnableAntiAFK", 1,
    "EnableRhythm", 1,
    "ShowOverlayHUD", 1,
    "AlwaysOnTop", 1,
    "CustomFishHex", "434B5B",
    "CustomBarHex", "FFFFFF",
    "Kp", 0.60,
    "Kd", 0.52,
    "VelSmooth", 0.28,
    "StopMult", 0.28,
    "GeminiApiKey", "",
    "GeminiModel", "gemini-2.5-flash"
)

; Game geometry (auto-updated from Roblox window)
global GameRect := { x: 0, y: 0, w: A_ScreenWidth, h: A_ScreenHeight }
global BarRect := { x: 0, y: 0, w: 600, h: 40 }
global ShakeRect := { x: 0, y: 0, w: 1200, h: 700 }
global RhythmRect := { x: 0, y: 0, w: 800, h: 200 }
global RhythmHeld := [false, false, false, false]

LoadConfig()
UpdateGameGeometry()

; ============================================================================
;   FAST GDI CAPTURE CLASS (BitBlt -> 32-bit BGRA DIBSection)
; ============================================================================
class FastGdiCapture {
    hMemDC := 0
    hBitmap := 0
    hOldBitmap := 0
    pBits := 0
    w := 0
    h := 0

    __Delete() {
        this.Release()
    }

    Release() {
        if (this.hMemDC) {
            if (this.hOldBitmap)
                DllCall("SelectObject", "Ptr", this.hMemDC, "Ptr", this.hOldBitmap)
            if (this.hBitmap)
                DllCall("DeleteObject", "Ptr", this.hBitmap)
            DllCall("DeleteDC", "Ptr", this.hMemDC)
        }
        this.hMemDC := 0
        this.hBitmap := 0
        this.hOldBitmap := 0
        this.pBits := 0
        this.w := 0
        this.h := 0
    }

    EnsureSize(w, h) {
        w := Max(1, Integer(w))
        h := Max(1, Integer(h))
        if (this.w == w && this.h == h && this.pBits != 0)
            return true

        this.Release()
        hScreenDC := DllCall("GetDC", "Ptr", 0, "Ptr")
        this.hMemDC := DllCall("CreateCompatibleDC", "Ptr", hScreenDC, "Ptr")

        bi := Buffer(40, 0)
        NumPut("UInt", 40, bi, 0)
        NumPut("Int", w, bi, 4)
        NumPut("Int", -h, bi, 8)     ; top-down DIB
        NumPut("UShort", 1, bi, 12)
        NumPut("UShort", 32, bi, 14) ; 32-bit BGRA
        NumPut("UInt", 0, bi, 16)    ; BI_RGB

        pBits := 0
        this.hBitmap := DllCall("CreateDIBSection", "Ptr", this.hMemDC, "Ptr", bi.Ptr, "UInt", 0, "Ptr*", &pBits, "Ptr", 0, "UInt", 0, "Ptr")
        if (!this.hBitmap || !pBits) {
            DllCall("ReleaseDC", "Ptr", 0, "Ptr", hScreenDC)
            this.Release()
            return false
        }
        this.hOldBitmap := DllCall("SelectObject", "Ptr", this.hMemDC, "Ptr", this.hBitmap, "Ptr")
        DllCall("ReleaseDC", "Ptr", 0, "Ptr", hScreenDC)

        this.pBits := pBits
        this.w := w
        this.h := h
        return true
    }

    Grab(x, y, w, h) {
        if (!this.EnsureSize(w, h))
            return false
        hScreenDC := DllCall("GetDC", "Ptr", 0, "Ptr")
        ok := DllCall("BitBlt", "Ptr", this.hMemDC, "Int", 0, "Int", 0, "Int", this.w, "Int", this.h, "Ptr", hScreenDC, "Int", Integer(x), "Int", Integer(y), "UInt", 0x00CC0020)
        DllCall("ReleaseDC", "Ptr", 0, "Ptr", hScreenDC)
        return ok != 0
    }

    ; Returns 0xRRGGBB at local (lx, ly)
    GetRGB(lx, ly) {
        c := NumGet(this.pBits, (ly * this.w + lx) * 4, "UInt")
        return c & 0xFFFFFF
    }
}

global BarCap := FastGdiCapture()
global ShakeCap := FastGdiCapture()
global RhythmCap := FastGdiCapture()

; ============================================================================
;   COLOR & PIXEL SCANNING (MEMORY BUFFER — 60-120 FPS)
; ============================================================================
ColorMatch(rgb, targetRGB, tol) {
    r1 := (rgb >> 16) & 0xFF, g1 := (rgb >> 8) & 0xFF, b1 := rgb & 0xFF
    r2 := (targetRGB >> 16) & 0xFF, g2 := (targetRGB >> 8) & 0xFF, b2 := targetRGB & 0xFF
    return (Abs(r1 - r2) <= tol && Abs(g1 - g2) <= tol && Abs(b1 - b2) <= tol)
}

ParseHexColor(hexStr, fallback := 0x434B5B) {
    clean := RegExReplace(Trim(hexStr), "^(0x|#)", "")
    if RegExMatch(clean, "^[0-9A-Fa-f]{6}$")
        return Integer("0x" clean)
    return fallback
}

GetThemePalette() {
    global Cfg
    theme := Integer(Cfg["BarTheme"])
    if (theme == 3) {
        ; Dark / Symphony Rod
        return {
            fishColors: [0xFFFFFF, 0xD6C35A],
            fishTol: 18,
            barColors: [0x111111, 0x000000, 0x1A1A1A],
            barTol: 20,
            arrowColors: [0x848587, 0xCCCCCC],
            arrowTol: 12,
            barIsPoint: false
        }
    } else if (theme == 4) {
        ; Astralius / Destiny
        return {
            fishColors: [0xD4C05B, 0xE6D267],
            fishTol: 26,
            barColors: [0xDCB9FA, 0xE5C8FF],
            barTol: 26,
            arrowColors: [0x848587, 0x878584],
            arrowTol: 12,
            barIsPoint: true
        }
    } else if (theme == 5) {
        ; Custom colors from GUI
        return {
            fishColors: [ParseHexColor(Cfg["CustomFishHex"], 0x434B5B)],
            fishTol: 18,
            barColors: [ParseHexColor(Cfg["CustomBarHex"], 0xFFFFFF)],
            barTol: 22,
            arrowColors: [0x848587, 0x878584],
            arrowTol: 12,
            barIsPoint: false
        }
    } else {
        ; Standard Fisch rods (also used as primary fish palette in Auto mode)
        return {
            fishColors: [0x434B5B, 0x5B4B43, 0x29CAF5, 0x0C4125],
            fishTol: 12,
            barColors: [0xFFFFFF, 0xF1F1F1],
            barTol: 18,
            arrowColors: [0x848587, 0x878584],
            arrowTol: 10,
            barIsPoint: false
        }
    }
}

; Estimates track background RGB on a row by comparing left-edge vs right-edge homogeneity
; Skips outer border decorations (swords/ornaments) by starting 12px inside BarRect
EstimateTrackBg(pBits, w, row) {
    rowOff := row * w * 4
    pad := Max(10, Floor(w * 0.025))
    segW := Max(14, Floor(w * 0.14))

    ; Left segment
    lR := 0, lG := 0, lB := 0, ln := 0
    x := pad
    xEnd := Min(w - pad, pad + segW)
    while (x < xEnd) {
        c := NumGet(pBits, rowOff + x * 4, "UInt")
        lB += c & 0xFF, lG += (c >> 8) & 0xFF, lR += (c >> 16) & 0xFF
        ln++, x += 3
    }
    if (ln == 0)
        return { r: 0, g: 0, b: 0, noise: 999 }
    lR := lR // ln, lG := lG // ln, lB := lB // ln

    ; Right segment
    rR := 0, rG := 0, rB := 0, rn := 0
    xStart := Max(pad, w - pad - segW)
    x := xStart
    while (x < w - pad) {
        c := NumGet(pBits, rowOff + x * 4, "UInt")
        rB += c & 0xFF, rG += (c >> 8) & 0xFF, rR += (c >> 16) & 0xFF
        rn++, x += 3
    }
    if (rn == 0)
        return { r: lR, g: lG, b: lB, noise: 999 }
    rR := rR // rn, rG := rG // rn, rB := rB // rn

    lVar := 0, x := pad
    while (x < xEnd) {
        c := NumGet(pBits, rowOff + x * 4, "UInt")
        lVar += Abs((c & 0xFF) - lB) + Abs(((c >> 8) & 0xFF) - lG) + Abs(((c >> 16) & 0xFF) - lR)
        x += 3
    }
    rVar := 0, x := xStart
    while (x < w - pad) {
        c := NumGet(pBits, rowOff + x * 4, "UInt")
        rVar += Abs((c & 0xFF) - rB) + Abs(((c >> 8) & 0xFF) - rG) + Abs(((c >> 16) & 0xFF) - rR)
        x += 3
    }

    if (lVar <= rVar)
        return { r: lR, g: lG, b: lB, noise: lVar // ln }
    return { r: rR, g: rG, b: rB, noise: rVar // rn }
}

ScanRowForBar(pBits, w, sy) {
    global CachedBg, InReelMinigame
    bg := EstimateTrackBg(pBits, w, sy)
    if (InReelMinigame) {
        if (IsObject(CachedBg)) {
            ; Inside real reel minigame: if track bg suddenly shifts away -> minigame ended!
            bgShift := Abs(bg.r - CachedBg.r) + Abs(bg.g - CachedBg.g) + Abs(bg.b - CachedBg.b)
            if (bgShift > 60)
                return { found: false, l: -1, r: -1, w: 0, noise: 999 }
            if (bg.noise > 24)
                bg := CachedBg
        } else {
            if (bg.noise > 24)
                return { found: false, l: -1, r: -1, w: 0, noise: bg.noise }
            CachedBg := { r: bg.r, g: bg.g, b: bg.b, noise: bg.noise }
        }
    } else {
        ; While waiting for bite / shaking: require VERY uniform UI track (noise <= 10, real UI track has noise 0..5!)
        if (bg.noise > 10)
            return { found: false, l: -1, r: -1, w: 0, noise: bg.noise }
    }

    thr := Max(42, Min(110, bg.noise * 3 + 38))
    rowOff := sy * w * 4
    minW := Max(16, Floor(w * 0.04))
    maxW := Floor(w * 0.52) ; Real Fisch control bars never exceed ~52% of track width (rejects huge snow/pier blobs!)

    bestL := -1, bestR := -1, bestLen := 0
    curL := -1, gap := 0
    x := 4
    while (x < w - 4) {
        c := NumGet(pBits, rowOff + x * 4, "UInt")
        diff := Abs(((c >> 16) & 0xFF) - bg.r) + Abs(((c >> 8) & 0xFF) - bg.g) + Abs((c & 0xFF) - bg.b)
        if (diff >= thr) {
            if (curL < 0)
                curL := x
            gap := 0
        } else if (curL >= 0) {
            gap += 3
            if (gap > 9) {
                runR := x - gap
                runLen := runR - curL + 1
                if (runLen > bestLen && runLen <= maxW) {
                    bestLen := runLen, bestL := curL, bestR := runR
                }
                curL := -1, gap := 0
            }
        }
        x += 3
    }
    if (curL >= 0) {
        runR := (w - 5) - gap
        runLen := runR - curL + 1
        if (runLen > bestLen && runLen <= maxW) {
            bestLen := runLen, bestL := curL, bestR := runR
        }
    }
    if (bestLen >= minW)
        return { found: true, l: bestL, r: bestR, w: bestLen, noise: bg.noise }
    return { found: false, l: -1, r: -1, w: 0, noise: bg.noise }
}

; Fast auto-row color-agnostic bar detector (caches track row for 60-100 FPS!)
FindBarUniversal(pBits, w, h, barRectX) {
    global CachedTrackRow

    ; Fast path: check cached track row first
    if (CachedTrackRow >= 2 && CachedTrackRow < h - 2) {
        r := ScanRowForBar(pBits, w, CachedTrackRow)
        if (r.found) {
            return {
                found: true,
                row: CachedTrackRow,
                barLeft: barRectX + r.l,
                barRight: barRectX + r.r,
                barWidth: r.w,
                barCenter: barRectX + Round((r.l + r.r) / 2.0)
            }
        }
    }

    ; Full vertical sweep in lower 65% of BarCap (upper 35% is reserved for floating Astraeus golden orb!)
    bestScore := -99999
    bestRes := 0
    bestRow := -1
    maxNoise := InReelMinigame ? 22 : 10
    y := Max(4, Floor(h * 0.35))
    while (y < h - 7) {
        r := ScanRowForBar(pBits, w, y)
        if (r.found && r.noise <= maxNoise) {
            r2 := ScanRowForBar(pBits, w, y + 3)
            if (r2.found && r2.noise <= (maxNoise + 4) && Abs(((r.l + r.r) / 2.0) - ((r2.l + r2.r) / 2.0)) <= 16) {
                ; When NOT yet in reel minigame, verify this is a thin UI strip (not a giant background patch of snow/pier):
                ; Pixels 22px above OR below the strip must differ from the strip's track background!
                stripOk := true
                if (!InReelMinigame && y >= 22 && y < h - 22) {
                    bgMid := EstimateTrackBg(pBits, w, y)
                    bgUp := EstimateTrackBg(pBits, w, y - 20)
                    bgDn := EstimateTrackBg(pBits, w, y + 20)
                    dUp := Abs(bgUp.r - bgMid.r) + Abs(bgUp.g - bgMid.g) + Abs(bgUp.b - bgMid.b)
                    dDn := Abs(bgDn.r - bgMid.r) + Abs(bgDn.g - bgMid.g) + Abs(bgDn.b - bgMid.b)
                    if (dUp < 30 && dDn < 30)
                        stripOk := false
                }
                if (stripOk) {
                    score := r.w - (r.noise * 8)
                    if (score > bestScore) {
                        bestScore := score
                        bestRes := r
                        bestRow := y
                    }
                }
            }
        }
        y += 3
    }

    if (bestRow >= 0) {
        CachedTrackRow := bestRow
        return {
            found: true,
            row: bestRow,
            barLeft: barRectX + bestRes.l,
            barRight: barRectX + bestRes.r,
            barWidth: bestRes.w,
            barCenter: barRectX + Round((bestRes.l + bestRes.r) / 2.0)
        }
    }

    CachedTrackRow := -1
    return { found: false, row: -1, barLeft: -1, barRight: -1, barWidth: 0, barCenter: -1 }
}

; Vertical-needle fallback detector with wide +/-14px neighborhood (handles wide icons & thin needles)
FindFishUniversal(pBits, w, h, barRectX, trackRow) {
    rMid := (trackRow >= 4 && trackRow < h - 4) ? trackRow : Floor(h / 2)
    sampleRows := [Max(1, rMid - 4), rMid, Min(h - 2, rMid + 4)]
    off := Max(10, Min(18, Floor(w * 0.022)))

    bestScore := 0
    bestX := -1
    x := off + 2
    while (x < w - off - 2) {
        score := 0
        rowsHit := 0
        for sy in sampleRows {
            rowOff := sy * w * 4
            cMid := NumGet(pBits, rowOff + x * 4, "UInt")
            cL := NumGet(pBits, rowOff + (x - off) * 4, "UInt")
            cR := NumGet(pBits, rowOff + (x + off) * 4, "UInt")
            dL := Abs(((cMid >> 16) & 0xFF) - ((cL >> 16) & 0xFF)) + Abs(((cMid >> 8) & 0xFF) - ((cL >> 8) & 0xFF)) + Abs((cMid & 0xFF) - (cL & 0xFF))
            dR := Abs(((cMid >> 16) & 0xFF) - ((cR >> 16) & 0xFF)) + Abs(((cMid >> 8) & 0xFF) - ((cR >> 8) & 0xFF)) + Abs((cMid & 0xFF) - (cR & 0xFF))
            dLR := Abs(((cL >> 16) & 0xFF) - ((cR >> 16) & 0xFF)) + Abs(((cL >> 8) & 0xFF) - ((cR >> 8) & 0xFF)) + Abs((cL & 0xFF) - (cR & 0xFF))
            if (dL >= 75 && dR >= 75 && dLR < Min(dL, dR) * 0.9) {
                score += Min(dL, dR)
                rowsHit++
            }
        }
        if (rowsHit == 3 && score > bestScore) {
            bestScore := score
            bestX := x
        }
        x += 3
    }

    if (bestX >= 0)
        return { found: true, fishX: barRectX + bestX }
    return { found: false, fishX: -1 }
}

; Scans the captured bar buffer in memory and returns:
; { foundFish, fishX, foundBar, barLeft, barRight, barWidth, barCenter, foundArrow, arrowX }
ScanBarBuffer() {
    global BarCap, BarRect, GameRect, Cfg, CachedTrackRow
    theme := Integer(Cfg["BarTheme"])
    capY := BarRect.y
    capH := BarRect.h
    if (theme == 4) {
        ; Astralius sphere floats above the bar
        extra := Round(GameRect.h * 0.08)
        capY := Max(0, BarRect.y - extra)
        capH := BarRect.h + extra
    }

    if (!BarCap.Grab(BarRect.x, capY, BarRect.w, capH)) {
        return { foundFish: false, fishX: -1, foundBar: false, barLeft: -1, barRight: -1, barWidth: 0, barCenter: -1, foundArrow: false, arrowX: -1 }
    }

    pal := GetThemePalette()
    w := BarCap.w
    h := BarCap.h
    pBits := BarCap.pBits

    ; 1. Find Player Bar FIRST (so we know exact trackRow in windowed/fullscreen!)
    foundBar := false
    barLeft := -1, barRight := -1, barWidth := 0, barCenter := -1
    barSrc := "None"
    fishSrc := "None"
    trackRow := Floor(h / 2)

    if (theme == 1) {
        uBar := FindBarUniversal(pBits, w, h, BarRect.x)
        if (uBar.found) {
            foundBar := true
            barLeft := uBar.barLeft
            barRight := uBar.barRight
            barWidth := uBar.barWidth
            barCenter := uBar.barCenter
            trackRow := uBar.row
            barSrc := "Universal"
        }

        ; Level 2 (Astraeus Serenade): check for compact lavender-white star (r>210, g>180, b>210) on dark track
        ; Also overrides narrow Universal hits (<12% width) where Universal only caught the star itself!
        if (!foundBar || barWidth < Round(w * 0.12)) {
            starSum := 0, starHits := 0, starRowSum := 0
            starMinX := 99999, starMaxX := -1
            y := Max(4, Floor(h * 0.40))
            yLim := Min(h - 4, Ceil(h * 0.90))
            while (y < yLim) {
                rowOff := y * w * 4
                x := 10
                while (x < w - 10) {
                    c := NumGet(pBits, rowOff + x * 4, "UInt")
                    r := (c >> 16) & 0xFF, g := (c >> 8) & 0xFF, b := c & 0xFF
                    if (r > 210 && g > 180 && b > 210) {
                        starSum += x
                        starRowSum += y
                        starHits++
                        if (x < starMinX)
                            starMinX := x
                        if (x > starMaxX)
                            starMaxX := x
                    }
                    x += 3
                }
                y += 3
            }
            if (starHits >= 4 && (starMaxX - starMinX) <= Round(w * 0.15)) {
                candRow := Round(starRowSum / starHits)
                bgCheck := EstimateTrackBg(pBits, w, candRow)
                bgLum := (bgCheck.r + bgCheck.g + bgCheck.b) // 3
                if (bgCheck.noise <= 24 && bgLum < 95) {
                    foundBar := true
                    trackRow := candRow
                    CachedTrackRow := trackRow
                    barCenter := BarRect.x + Round(starSum / starHits)
                    barWidth := Round(w * 0.30)
                    barLeft := barCenter - Round(barWidth / 2)
                    barRight := barCenter + Round(barWidth / 2)
                    barSrc := "Star"
                }
            }
        }
    }

    if (!foundBar && theme != 1) {
        ; Palette-based bar scan (primary for themes 2-5, fallback for Auto)
        bestRunLen := 0
        bestRunL := -1
        bestRunR := -1
        bestRow := trackRow

        y := 4
        while (y < h - 4) {
            rowOff := y * w * 4
            curL := -1
            gap := 0
            x := 2
            while (x < w - 2) {
                rgb := NumGet(pBits, rowOff + x * 4, "UInt") & 0xFFFFFF
                isBar := false
                for bc in pal.barColors {
                    if ColorMatch(rgb, bc, pal.barTol) {
                        isBar := true
                        break
                    }
                }
                if (isBar) {
                    if (curL < 0)
                        curL := x
                    gap := 0
                } else if (curL >= 0) {
                    gap += 2
                    if (gap > 8) {
                        runR := x - gap
                        runLen := runR - curL
                        if (runLen > bestRunLen) {
                            bestRunLen := runLen, bestRunL := curL, bestRunR := runR, bestRow := y
                        }
                        curL := -1, gap := 0
                    }
                }
                x += 2
            }
            if (curL >= 0) {
                runR := (w - 3) - gap
                runLen := runR - curL
                if (runLen > bestRunLen) {
                    bestRunLen := runLen, bestRunL := curL, bestRunR := runR, bestRow := y
                }
            }
            y += 4
        }

        minBarPx := pal.barIsPoint ? 4 : Max(20, Round(w * 0.035))
        if (bestRunLen >= minBarPx) {
            foundBar := true
            barLeft := BarRect.x + bestRunL
            barRight := BarRect.x + bestRunR
            barWidth := bestRunLen
            barCenter := BarRect.x + Round((bestRunL + bestRunR) / 2)
            trackRow := bestRow
        }
    }

    ; 2. Find Fish X
    fishSumX := 0
    fishHits := 0
    fishRows := (theme == 4) ? [Floor(h * 0.25), Floor(h * 0.45), trackRow] : [Max(1, trackRow - 3), trackRow, Min(h - 2, trackRow + 3)]

    ; Astraeus Serenade floating GOLDEN ORB above the needle (works day AND night in total darkness!)
    if (theme == 1 && barSrc == "Star") {
        orbTop := Max(2, trackRow - Round(GameRect.h * 0.085))
        orbBot := Max(orbTop + 4, trackRow - Round(GameRect.h * 0.032))
        orbSum := 0, orbHits := 0
        y := orbTop
        while (y <= orbBot) {
            rowOff := y * w * 4
            x := 6
            while (x < w - 6) {
                c := NumGet(pBits, rowOff + x * 4, "UInt")
                r := (c >> 16) & 0xFF, g := (c >> 8) & 0xFF, b := c & 0xFF
                if (r > 195 && g > 170 && b < 130) {
                    orbSum += x
                    orbHits++
                }
                x += 3
            }
            y += 3
        }
        if (orbHits >= 3) {
            fishSumX := orbSum
            fishHits := orbHits
            fishSrc := "AstraeusOrb"
        }
    }

    ; Check SOLID VERTICAL golden/yellow fish (Fate's Blade etc.) — requires y-4, y, y+4 all golden
    ; so thin diagonal yellow '<' / '>' arrows (like on Astraeus Serenade) are NEVER mistaken for fish!
    if (fishHits < 2 && theme == 1 && trackRow >= 5 && trackRow < h - 5) {
        goldSum := 0, goldHits := 0
        rUp := (trackRow - 4) * w * 4
        rMid := trackRow * w * 4
        rDn := (trackRow + 4) * w * 4
        x := 6
        while (x < w - 6) {
            c1 := NumGet(pBits, rUp + x * 4, "UInt")
            c2 := NumGet(pBits, rMid + x * 4, "UInt")
            c3 := NumGet(pBits, rDn + x * 4, "UInt")
            if (((c1 >> 16) & 0xFF) > 205 && ((c1 >> 8) & 0xFF) > 170 && (c1 & 0xFF) < 105
             && ((c2 >> 16) & 0xFF) > 205 && ((c2 >> 8) & 0xFF) > 170 && (c2 & 0xFF) < 105
             && ((c3 >> 16) & 0xFF) > 205 && ((c3 >> 8) & 0xFF) > 170 && (c3 & 0xFF) < 105) {
                goldSum += x
                goldHits++
            }
            x += 2
        }
        if (goldHits >= 2) {
            fishSumX := goldSum
            fishHits := goldHits
            fishSrc := "Gold"
        }
    }

    if (fishHits < 2) {
        for sy in fishRows {
            rowOff := sy * w * 4
            x := 4
            while (x < w - 4) {
                rgb := NumGet(pBits, rowOff + x * 4, "UInt") & 0xFFFFFF
                for fc in pal.fishColors {
                    if ColorMatch(rgb, fc, pal.fishTol) {
                        fishSumX += x
                        fishHits++
                        break
                    }
                }
                x += 2
            }
        }
        if (fishHits >= 2)
            fishSrc := "Palette"
    }

    foundFish := (fishHits >= 2)
    fishX := foundFish ? (BarRect.x + Round(fishSumX / fishHits)) : -1

    ; Protruding dark needle detector ONLY when barSrc == "Star" (Astraeus) OR already inside active reel minigame
    ; (prevents false start on dark pier plank seams during Shake/wait!)
    if (!foundFish && (barSrc == "Star" || InReelMinigame) && theme == 1 && foundBar) {
        nSum := 0, nHits := 0
        offN := Max(8, Min(14, Floor(w * 0.018)))
        for dyPct in [0.036, 0.028] {
            yProbe := trackRow - Round(GameRect.h * dyPct)
            if (yProbe < 1 || yProbe >= h - 1)
                continue
            rowOff := yProbe * w * 4
            x := offN + 4
            while (x < w - offN - 4) {
                cm := NumGet(pBits, rowOff + x * 4, "UInt")
                rm := (cm >> 16) & 0xFF, gm := (cm >> 8) & 0xFF, bm := cm & 0xFF
                if (rm < 78 && gm < 72 && bm < 88) {
                    cl := NumGet(pBits, rowOff + (x - offN) * 4, "UInt")
                    cr := NumGet(pBits, rowOff + (x + offN) * 4, "UInt")
                    dL := (((cl >> 16) & 0xFF) - rm) + (((cl >> 8) & 0xFF) - gm) + ((cl & 0xFF) - bm)
                    dR := (((cr >> 16) & 0xFF) - rm) + (((cr >> 8) & 0xFF) - gm) + ((cr & 0xFF) - bm)
                    if (dL > 85 && dR > 85) {
                        nSum += x
                        nHits++
                    }
                }
                x += 2
            }
            if (nHits >= 2)
                break
        }
        if (nHits >= 2) {
            foundFish := true
            fishX := BarRect.x + Round(nSum / nHits)
            fishSrc := "Needle"
        }
    }

    ; Universal fallback fish detector ONLY when already inside active reel minigame (never triggers false start on pier planks!)
    if (!foundFish && InReelMinigame && theme == 1 && foundBar) {
        uFish := FindFishUniversal(pBits, w, h, BarRect.x, trackRow)
        if (uFish.found) {
            foundFish := true
            fishX := uFish.fishX
            fishSrc := "Universal"
        }
    }

    ; 3. Fallback Arrow X (only scan if bar not found)
    foundArrow := false
    arrowX := -1
    if (!foundBar && foundFish) {
        arrowSum := 0
        arrowHits := 0
        rowOff := trackRow * w * 4
        x := 4
        while (x < w - 4) {
            rgb := NumGet(pBits, rowOff + x * 4, "UInt") & 0xFFFFFF
            for ac in pal.arrowColors {
                if ColorMatch(rgb, ac, pal.arrowTol) {
                    arrowSum += x
                    arrowHits++
                    break
                }
            }
            x += 3
        }
        if (arrowHits >= 2) {
            foundArrow := true
            arrowX := BarRect.x + Round(arrowSum / arrowHits)
        }
    }

    return {
        foundFish: foundFish,
        fishX: fishX,
        foundBar: foundBar,
        barLeft: barLeft,
        barRight: barRight,
        barWidth: barWidth,
        barCenter: barCenter,
        foundArrow: foundArrow,
        arrowX: arrowX,
        barSrc: barSrc,
        fishSrc: fishSrc,
        trackRow: trackRow
    }
}

; Fast BitBlt scan for visual Shake button (skips already-clicked stuck spots like white nicknames/snow!)
FindShakeCircle(&outX, &outY, ignoredSpots := 0) {
    global ShakeCap, ShakeRect
    if (!ShakeCap.Grab(ShakeRect.x, ShakeRect.y, ShakeRect.w, ShakeRect.h))
        return false

    w := ShakeCap.w
    h := ShakeCap.h
    pBits := ShakeCap.pBits

    y := 16
    while (y < h - 16) {
        rowOff := y * w * 4
        x := 16
        while (x < w - 16) {
            c := NumGet(pBits, rowOff + x * 4, "UInt")
            r := (c >> 16) & 0xFF, g := (c >> 8) & 0xFF, b := c & 0xFF
            if (r >= 244 && g >= 244 && b >= 244) {
                sx := ShakeRect.x + x
                sy := ShakeRect.y + y
                skip := false
                if IsObject(ignoredSpots) {
                    for pt in ignoredSpots {
                        if (Abs(sx - pt.x) <= 28 && Abs(sy - pt.y) <= 28) {
                            skip := true
                            break
                        }
                    }
                }
                if (!skip) {
                    cNear := NumGet(pBits, rowOff + (x + 2) * 4, "UInt")
                    cFarL := NumGet(pBits, rowOff + (x - 14) * 4, "UInt")
                    cFarU := NumGet(pBits, (y - 14) * w * 4 + x * 4, "UInt")
                    nearWhite := (((cNear >> 16) & 0xFF) >= 240 && ((cNear >> 8) & 0xFF) >= 240 && (cNear & 0xFF) >= 240)
                    farLDark := (((cFarL >> 16) & 0xFF) < 210 || ((cFarL >> 8) & 0xFF) < 210 || (cFarL & 0xFF) < 210)
                    farUDark := (((cFarU >> 16) & 0xFF) < 210 || ((cFarU >> 8) & 0xFF) < 210 || (cFarU & 0xFF) < 210)
                    if (nearWhite && (farLDark || farUDark)) {
                        outX := sx + Random(2, 6)
                        outY := sy + Random(2, 6)
                        return true
                    }
                }
            }
            x += 3
        }
        y += 3
    }
    return false
}

; ============================================================================
;   HUMANIZER & INPUT HELPERS
; ============================================================================
RandGauss(mean, stdDev, minVal, maxVal) {
    u1 := Random(0.0001, 0.9999)
    u2 := Random(0.0001, 0.9999)
    z0 := Sqrt(-2.0 * Ln(u1)) * Cos(2.0 * 3.14159265358979 * u2)
    val := Round(mean + z0 * stdDev)
    return Max(minVal, Min(maxVal, val))
}

HumanSleep(baseMs, jitterPct := 0.15) {
    if (baseMs <= 0)
        return
    j := Max(3, Round(baseMs * jitterPct))
    ms := RandGauss(baseMs, j / 2.0, Max(4, baseMs - j), baseMs + j)
    Sleep ms
}

SetHold(down) {
    global IsMouseHeld
    if (down && !IsMouseHeld) {
        Click "Down"
        IsMouseHeld := true
    } else if (!down && IsMouseHeld) {
        Click "Up"
        IsMouseHeld := false
    }
}

ForceReleaseAll() {
    global IsMouseHeld, RhythmHeld
    Click "Up"
    Click "Right Up"
    IsMouseHeld := false
    ; Physical scan codes for A, S, D, F (work on both RU and EN keyboard layouts!)
    keys := ["sc01E", "sc01F", "sc020", "sc021"]
    Loop 4 {
        if (RhythmHeld[A_Index]) {
            SendEvent "{Blind}{" keys[A_Index] " up}"
            RhythmHeld[A_Index] := false
        }
    }
}

SmoothCameraTurn(deltaX, deltaY, durationMs := 520) {
    global IsRunning
    if (!IsRunning)
        return
    steps := Max(8, Round(durationMs / 16))
    Click "Right Down"
    Sleep Random(18, 32)
    prevProg := 0.0
    Loop steps {
        if (!IsRunning)
            break
        t := A_Index / steps
        prog := (t < 0.5) ? (2 * t * t) : (-1 + (4 - 2 * t) * t)
        diff := prog - prevProg
        prevProg := prog
        sx := Round(deltaX * diff)
        sy := Round(deltaY * diff)
        if (sx != 0 || sy != 0)
            DllCall("mouse_event", "UInt", 0x0001, "Int", sx, "Int", sy, "UInt", 0, "UInt", 0)
        Sleep Random(13, 18)
    }
    Click "Right Up"
    Sleep Random(25, 45)
}

CheckAntiAFK() {
    global LastAntiAFK, Cfg
    if (!Integer(Cfg["EnableAntiAFK"]))
        return
    interval := Random(360000, 480000) ; 6-8 min
    if (A_TickCount - LastAntiAFK > interval) {
        AddLog("Анти-AFK: лёгкий поворот камеры")
        dx := Random(25, 55) * (Random(0, 1) ? 1 : -1)
        SmoothCameraTurn(dx, Random(-6, 6), Random(550, 800))
        HumanSleep(280, 0.25)
        SmoothCameraTurn(-dx, Random(-4, 4), Random(550, 800))
        LastAntiAFK := A_TickCount
    }
}

; ============================================================================
;   GAME GEOMETRY (AUTO-SCALES TO ROBLOX CLIENT WINDOW)
; ============================================================================
UpdateGameGeometry() {
    global GameRect, BarRect, ShakeRect
    gx := 0, gy := 0, gw := A_ScreenWidth, gh := A_ScreenHeight
    if WinExist("ahk_exe RobloxPlayerBeta.exe") {
        try {
            WinGetClientPos(&cx, &cy, &cw, &ch, "ahk_exe RobloxPlayerBeta.exe")
            if (cw >= 800 && ch >= 500) {
                gx := cx, gy := cy, gw := cw, gh := ch
            }
        }
    }
    GameRect := { x: gx, y: gy, w: gw, h: gh }

    ; Wide vertical band (71.5%..87.5%) so track, protruding needles, AND Astraeus floating golden orb are all inside BarCap
    bLeft := gx + Round(gw / 3.3160)
    bRight := gx + Round(gw / 1.4317)
    bTop := gy + Round(gh * 0.715)
    bBottom := gy + Round(gh * 0.875)
    BarRect := { x: bLeft, y: bTop, w: Max(100, bRight - bLeft), h: Max(70, bBottom - bTop) }

    sLeft := gx + Round(gw / 4.6545)
    sRight := gx + Round(gw / 1.2736)
    sTop := gy + Round(gh / 14.08)
    sBottom := gy + Round(gh / 1.3409)
    ShakeRect := { x: sLeft, y: sTop, w: Max(200, sRight - sLeft), h: Max(200, sBottom - sTop) }

    rLeft := gx + Round(gw * 0.28)
    rRight := gx + Round(gw * 0.72)
    rTop := gy + Round(gh * 0.64)
    rBottom := gy + Round(gh * 0.84)
    RhythmRect := { x: rLeft, y: rTop, w: Max(200, rRight - rLeft), h: Max(80, rBottom - rTop) }
}

; ============================================================================
;   RHYTHM MINIGAME ENGINE (4-LANE A / S / D / F — PREDICTIVE MANIA ENGINE)
; ============================================================================
DetectRhythmGame(&lanesOut) {
    global RhythmCap, RhythmRect
    lanesOut := 0
    if (!RhythmCap.Grab(RhythmRect.x, RhythmRect.y, RhythmRect.w, RhythmRect.h))
        return false

    w := RhythmCap.w
    h := RhythmCap.h
    pBits := RhythmCap.pBits

    ; 4 horizontal quarters for A (cyan), S (purple), D (yellow), F (pink)
    bounds := [[0.00, 0.28], [0.25, 0.52], [0.48, 0.75], [0.72, 1.00]]
    cxs := [0, 0, 0, 0]
    cys := [0, 0, 0, 0]
    foundCount := 0
    darkCenters := 0

    Loop 4 {
        idx := A_Index
        x0 := Floor(w * bounds[idx][1])
        x1 := Ceil(w * bounds[idx][2]) - 1
        minX := 99999, maxX := -1, minY := 99999, maxY := -1, hits := 0

        y := 2
        while (y < h - 2) {
            rowOff := y * w * 4
            x := x0
            while (x <= x1) {
                c := NumGet(pBits, rowOff + x * 4, "UInt")
                r := (c >> 16) & 0xFF, g := (c >> 8) & 0xFF, b := c & 0xFF
                ok := false
                if (idx == 1)
                    ok := (b > 190 && g > 190 && r < 145)       ; A: Cyan
                else if (idx == 2)
                    ok := (b > 190 && r > 100 && g < 145)       ; S: Purple
                else if (idx == 3)
                    ok := (r > 210 && g > 200 && b < 205)       ; D: Yellow
                else
                    ok := (r > 200 && b > 140 && g < 145)       ; F: Pink

                if (ok) {
                    hits++
                    if (x < minX)
                        minX := x
                    if (x > maxX)
                        maxX := x
                    if (y < minY)
                        minY := y
                    if (y > maxY)
                        maxY := y
                }
                x += 3
            }
            y += 3
        }

        if (hits >= 10 && (maxX - minX) >= 24 && (maxY - minY) >= 20) {
            lcx := Round((minX + maxX) / 2.0)
            lcy := Round((minY + maxY) / 2.0)
            cxs[idx] := RhythmRect.x + lcx
            cys[idx] := RhythmRect.y + lcy
            foundCount++
            ; Verify hollow dark center inside the ring (eliminates false triggers on bright UI/world!)
            cc := NumGet(pBits, (lcy * w + lcx) * 4, "UInt")
            lum := (((cc >> 16) & 0xFF) + ((cc >> 8) & 0xFF) + (cc & 0xFF)) // 3
            if (lum < 85)
                darkCenters++
        }
    }

    if (foundCount < 3 || darkCenters < 2)
        return false

    ; Require at least 3 rings to be horizontally aligned (within 14px Y)
    alignedY := -1
    Loop 4 {
        i := A_Index
        if (cys[i] == 0)
            continue
        cnt := 0, yS := 0
        Loop 4 {
            j := A_Index
            if (cys[j] > 0 && Abs(cys[j] - cys[i]) <= 14) {
                cnt++
                yS += cys[j]
            }
        }
        if (cnt >= 3) {
            alignedY := Round(yS / cnt)
            break
        }
    }
    if (alignedY < 0)
        return false

    ; Fill in any 1 missing lane by exact linear spacing
    if (foundCount == 3) {
        if (cxs[1] == 0)
            cxs[1] := cxs[2] - (cxs[3] - cxs[2])
        else if (cxs[2] == 0)
            cxs[2] := Round((cxs[1] + cxs[3]) / 2.0)
        else if (cxs[3] == 0)
            cxs[3] := Round((cxs[2] + cxs[4]) / 2.0)
        else if (cxs[4] == 0)
            cxs[4] := cxs[3] + (cxs[3] - cxs[2])
    }

    lanesOut := { x: cxs, y: alignedY }
    return true
}

RunRhythmMinigame(lanes) {
    global IsRunning, RhythmCap, RhythmHeld, Cfg, CurrentFps, GameRect, QpcFreq

    isStealth := (Integer(Cfg["StealthMode"]) == 1)
    ; Physical scan codes for A, S, D, F (work on BOTH Russian and English layouts!)
    keys := ["sc01E", "sc01F", "sc020", "sc021"]
    RhythmHeld := [false, false, false, false]
    prevY := [-1, -1, -1, -1]
    prevT := [0, 0, 0, 0]
    speed := [0.0, 0.0, 0.0, 0.0]
    fired := [false, false, false, false]
    pressAt := [0, 0, 0, 0]

    ; Capture tall vertical lane region ABOVE the rings so we track falling notes & predict exact hit timing!
    xLeft := Max(0, lanes.x[1] - 45)
    xRight := Min(A_ScreenWidth - 1, lanes.x[4] + 45)
    capW := Max(120, xRight - xLeft + 1)
    trackAbove := Round(GameRect.h * 0.44)
    yTop := Max(0, lanes.y - trackAbove)
    capH := Min(A_ScreenHeight - yTop, trackAbove + 45)
    hitY := lanes.y - yTop
    ringRadius := Max(24, Round(GameRect.h * 0.044))
    scanStopY := Max(20, hitY - ringRadius - 4) ; Stop just above the static ring outline!
    minNoteH := Max(12, Round(GameRect.h * 0.015))
    leadMs := isStealth ? 48 : 42

    localXs := [lanes.x[1] - xLeft, lanes.x[2] - xLeft, lanes.x[3] - xLeft, lanes.x[4] - xLeft]

    startT := A_TickCount
    lastRingSeen := A_TickCount
    maxMs := 65000
    frames := 0
    fpsTimer := A_TickCount
    notesHit := 0

    AddLog(Format("Ритм (A S D F) старт: X=[{1},{2},{3},{4}] Y={5}", lanes.x[1], lanes.x[2], lanes.x[3], lanes.x[4], lanes.y))
    SetStatus("РИТМ-ИГРА (A S D F)", "cCBA6F7")

    while (IsRunning) {
        if (A_TickCount - startT > maxMs) {
            AddLog("Таймаут ритм-игры (65с)")
            break
        }

        if (!RhythmCap.Grab(xLeft, yTop, capW, capH)) {
            Sleep 4
            continue
        }

        frames++
        if (A_TickCount - fpsTimer >= 500) {
            CurrentFps := Round(frames * 1000 / Max(1, A_TickCount - fpsTimer))
            frames := 0
            fpsTimer := A_TickCount
        }

        tNow := 0
        DllCall("QueryPerformanceCounter", "Int64*", &tNow)
        pBits := RhythmCap.pBits
        ringsAlive := 0

        Loop 4 {
            idx := A_Index
            lx := localXs[idx]

            ; 1. Verify ring rim is still visible at (lx, hitY - ringRadius) or (lx + ringRadius, hitY)
            rimX := Min(capW - 2, lx + ringRadius)
            cRim := NumGet(pBits, (hitY * capW + rimX) * 4, "UInt")
            rR := (cRim >> 16) & 0xFF, gR := (cRim >> 8) & 0xFF, bR := cRim & 0xFF
            if (Max(rR, gR, bR) > 130 && (Max(rR, gR, bR) - Min(rR, gR, bR)) > 35)
                ringsAlive++

            ; 2. Scan lane center column from top down to just above the ring rim for lowest falling note
            lowTop := -1, lowBot := -1, runS := -1
            y := 4
            while (y < scanStopY) {
                v := NumGet(pBits, (y * capW + lx) * 4, "UInt")
                r := (v >> 16) & 0xFF, g := (v >> 8) & 0xFF, b := v & 0xFF
                mx := Max(r, g, b), mn := Min(r, g, b)
                if (mx > 105 && (mx - mn) > 38) {
                    if (runS < 0)
                        runS := y
                } else {
                    if (runS >= 0 && (y - runS) >= minNoteH) {
                        lowTop := runS
                        lowBot := y - 1
                    }
                    runS := -1
                }
                y += 2
            }
            if (runS >= 0 && (scanStopY - runS) >= minNoteH) {
                lowTop := runS
                lowBot := scanStopY - 1
            }

            ; Also check if note/hold-tail is currently inside the ring center
            cIn := NumGet(pBits, (hitY * capW + lx) * 4, "UInt")
            rIn := (cIn >> 16) & 0xFF, gIn := (cIn >> 8) & 0xFF, bIn := cIn & 0xFF
            inRing := (Max(rIn, gIn, bIn) > 125 && (Max(rIn, gIn, bIn) - Min(rIn, gIn, bIn)) > 35)

            ; Release held key once note/tail has passed (min hold 35ms)
            if (RhythmHeld[idx] && !inRing && (A_TickCount - pressAt[idx] >= 38)) {
                SendEvent "{Blind}{" keys[idx] " up}"
                RhythmHeld[idx] := false
            }

            if (lowBot < 0) {
                if (inRing && !RhythmHeld[idx] && !fired[idx]) {
                    SendEvent "{Blind}{" keys[idx] " down}"
                    RhythmHeld[idx] := true
                    fired[idx] := true
                    pressAt[idx] := A_TickCount
                    notesHit++
                } else if (!inRing) {
                    fired[idx] := false
                    prevY[idx] := -1
                }
                continue
            }

            cy := (lowTop + lowBot) / 2.0
            if (prevY[idx] >= 0 && cy < prevY[idx] - 45)
                fired[idx] := false ; New note appeared higher up!

            if (prevY[idx] >= 0 && prevT[idx] > 0) {
                dt := (tNow - prevT[idx]) / QpcFreq
                if (dt > 0.001 && dt < 0.4 && cy > prevY[idx]) {
                    instSpd := (cy - prevY[idx]) / dt
                    speed[idx] := (speed[idx] > 10) ? (speed[idx] * 0.55 + instSpd * 0.45) : instSpd
                }
            }
            prevY[idx] := cy
            prevT[idx] := tNow

            ; Predict time-to-hit and fire key right on time!
            shouldHit := false
            if (!fired[idx]) {
                if (inRing) {
                    shouldHit := true
                } else if (speed[idx] > 30) {
                    tth := ((hitY - cy) / speed[idx]) * 1000.0
                    if (tth <= leadMs)
                        shouldHit := true
                }
            }

            if (shouldHit) {
                SendEvent "{Blind}{" keys[idx] " down}"
                RhythmHeld[idx] := true
                fired[idx] := true
                pressAt[idx] := A_TickCount
                notesHit++
            }
        }

        if (ringsAlive >= 2) {
            lastRingSeen := A_TickCount
        } else if (A_TickCount - lastRingSeen > 950) {
            AddLog("Ритм завершён (нажато нот: " notesHit ")")
            ForceReleaseAll()
            return true
        }

        Sleep 2
    }

    ForceReleaseAll()
    return false
}

; ============================================================================
;   CORE FISHING ENGINE (CAST -> SHAKE -> VELOCITY PD REEL / RHYTHM ASDF)
; ============================================================================
RunFishingLoop() {
    global IsRunning, FishCount, NextBreakAt, Cfg, InReelMinigame, CachedBg
    InReelMinigame := false
    CachedBg := 0

    UpdateGameGeometry()
    AddLog("Цикл запущен (" GameRect.w "x" GameRect.h ")")

    while (IsRunning) {
        CheckAntiAFK()

        ; If a Rhythm minigame is ALREADY on screen when pressing F1 -> play it immediately!
        rLanes := 0
        if (Integer(Cfg["EnableRhythm"]) && DetectRhythmGame(&rLanes)) {
            caughtR := RunRhythmMinigame(rLanes)
            if (!IsRunning)
                break
            if (caughtR) {
                FishCount++
                SetStatus("РИТМ ПРОЙДЕН (#" FishCount ")", "c94E2D5")
                AddLog("Ритм-улов #" FishCount " завершён")
            }
            HumanSleep(950, 0.15)
            continue
        }

        ; 1. Humanized Break
        breakEvery := Integer(Cfg["BreakEvery"])
        if (Integer(Cfg["EnableBreaks"]) && breakEvery > 0 && FishCount >= NextBreakAt) {
            SetStatus("ПЕРЕРЫВ (СТЕЛС)", "cFAB387")
            pauseSec := Random(8, 16)
            AddLog("Перерыв на " pauseSec " сек (имитация отдыха)")
            SmoothCameraTurn(Random(-55, 55), Random(-10, 10), Random(650, 950))
            tBreak := A_TickCount
            while (IsRunning && (A_TickCount - tBreak < pauseSec * 1000)) {
                Sleep 200
            }
            if (!IsRunning)
                break
            SmoothCameraTurn(Random(-30, 30), Random(-6, 6), Random(550, 800))
            NextBreakAt := FishCount + Max(5, breakEvery + Random(-3, 4))
        }

        ; 2. Cast
        SetStatus("ЗАБРОС УДОЧКИ", "c89B4FA")
        DoCast()
        if (!IsRunning)
            break

        ; Wait for bobber landing
        HumanSleep(1120, 0.12)
        if (!IsRunning)
            break

        ; 3. Wait for bite / Shake (detects BOTH standard reel bar AND A/S/D/F rhythm game!)
        rLanes := 0
        gameType := WaitForBiteAndShake(&rLanes)
        if (gameType == "") {
            if (!IsRunning)
                break
            SetStatus("ТАЙМАУТ -> ПЕРЕЗАБРОС", "cFAB387")
            AddLog("Таймаут поклёвки: сброс и перезаброс")
            ForceReleaseAll()
            HumanSleep(450, 0.20)
            continue
        }

        ; 4. Play detected minigame
        caught := false
        if (gameType == "rhythm") {
            caught := RunRhythmMinigame(rLanes)
        } else {
            SetStatus("ВЫВАЖИВАНИЕ (PD)", "cA6E3A1")
            caught := RunPrecisionReel()
            InReelMinigame := false
            CachedBg := 0
        }
        ForceReleaseAll()
        if (!IsRunning)
            break

        if (caught) {
            FishCount++
            SetStatus("РЫБА ПОЙМАНА (#" FishCount ")", "c94E2D5")
            AddLog("Улов #" FishCount " завершён")
        }

        ; Post-catch humanized delay
        postDelay := (Integer(Cfg["StealthMode"]) == 1) ? 1150 : 850
        HumanSleep(postDelay, 0.18)
    }

    ForceReleaseAll()
    SetStatus("НА ПАУЗЕ", "cFAB387")
    ClearOverlayHUD()
}

DoCast() {
    global Cfg, IsRunning
    if (!IsRunning)
        return
    ForceReleaseAll()
    HumanSleep(55, 0.20)

    baseCast := Integer(Cfg["CastMs"])
    stdDev := (Integer(Cfg["StealthMode"]) == 1) ? 38 : 18
    holdMs := RandGauss(baseCast, stdDev, 550, 1250)

    SetHold(true)
    Sleep holdMs
    SetHold(false)
    Sleep Random(40, 70)
}

WaitForBiteAndShake(&rhythmLanesOut) {
    global IsRunning, Cfg, CachedTrackRow, CachedBg
    CachedTrackRow := -1
    CachedBg := 0
    rhythmLanesOut := 0
    mode := Integer(Cfg["ShakeMode"]) ; 1=Auto (No-Shake smart), 2=Nav, 3=Visual, 4=Force No-Shake
    timeoutMs := Max(10, Integer(Cfg["BiteTimeoutSec"])) * 1000
    isStealth := (Integer(Cfg["StealthMode"]) == 1)
    enableRhythm := Integer(Cfg["EnableRhythm"])
    startT := A_TickCount
    navActive := false

    ; Phase check BEFORE touching UI Navigation (sc02B):
    ; Wait 450ms to see if minigame (reel or rhythm) already started (No-Shake rods!) so we never pollute focus with sc02B!
    preStart := A_TickCount
    preStreak := 0
    while (IsRunning && (A_TickCount - preStart < 450)) {
        if (enableRhythm) {
            rLanes := 0
            if DetectRhythmGame(&rLanes) {
                rhythmLanesOut := rLanes
                return "rhythm"
            }
        }
        res := ScanBarBuffer()
        if (res.foundFish && res.foundBar) {
            preStreak++
            if (preStreak >= 3) {
                AddLog(Format("СТАРТ REEL (No-Shake): Bar[{1}] x={2} w={3} | Fish[{4}] x={5} | row={6}", res.barSrc, res.barCenter, res.barWidth, res.fishSrc, res.fishX, res.trackRow))
                return "reel"
            }
        } else {
            preStreak := 0
        }
        Sleep 25
    }

    if (mode == 2) {
        ; Physical scan code sc02B = '\' key on ANY keyboard layout (RU / EN)
        SendEvent "{Blind}{sc02B down}"
        Sleep Random(28, 45)
        SendEvent "{Blind}{sc02B up}"
        Sleep Random(45, 75)
        SendEvent "{Blind}{Down down}"
        Sleep Random(20, 35)
        SendEvent "{Blind}{Down up}"
        Sleep Random(30, 50)
        navActive := true
        AddLog("Шейк: UI Navigation включён (sc02B)")
    }

    lastClickX := 0, lastClickY := 0, sameCount := 0
    ignoredSpots := []
    detectStreak := 0
    navPresses := 0

    while (IsRunning && (A_TickCount - startT < timeoutMs)) {
        if (enableRhythm) {
            rLanes := 0
            if DetectRhythmGame(&rLanes) {
                if (navActive) {
                    SendEvent "{Blind}{sc02B down}"
                    Sleep Random(22, 35)
                    SendEvent "{Blind}{sc02B up}"
                }
                rhythmLanesOut := rLanes
                return "rhythm"
            }
        }

        res := ScanBarBuffer()
        if (res.foundFish && res.foundBar) {
            detectStreak++
            if (detectStreak >= 3) {
                if (navActive) {
                    SendEvent "{Blind}{sc02B down}"
                    Sleep Random(22, 35)
                    SendEvent "{Blind}{sc02B up}"
                }
                AddLog(Format("СТАРТ REEL: Bar[{1}] x={2} w={3} | Fish[{4}] x={5} | row={6}", res.barSrc, res.barCenter, res.barWidth, res.fishSrc, res.fishX, res.trackRow))
                return "reel"
            }
        } else {
            detectStreak := 0
        }

        if (mode == 4) {
            SetStatus("ОЖИДАНИЕ КЛЁВА (NO-SHAKE)...", "c89DCEB")
            Sleep Random(30, 50)
        } else if (mode == 2) {
            SetStatus("ШЕЙК (НАВИГАЦИЯ)", "cFAB387")
            SendEvent "{Blind}{Down down}"
            Sleep Random(14, 24)
            SendEvent "{Blind}{Down up}"
            Sleep Random(12, 22)
            SendEvent "{Blind}{Enter down}"
            Sleep isStealth ? Random(24, 45) : Random(15, 26)
            SendEvent "{Blind}{Enter up}"
            navPresses++
            Sleep isStealth ? Random(45, 85) : Random(22, 42)
        } else if (mode == 1 || mode == 3) {
            cx := 0, cy := 0
            if FindShakeCircle(&cx, &cy, ignoredSpots) {
                SetStatus("ШЕЙК (АВТО-КЛИК)", "cFAB387")
                if (Abs(cx - lastClickX) <= 18 && Abs(cy - lastClickY) <= 18) {
                    sameCount++
                    if (sameCount >= 2) {
                        ; This white spot did not disappear after clicking -> it's snow/nickname, blacklist it!
                        ignoredSpots.Push({ x: cx, y: cy })
                        AddLog("Игнор статики (снег/ник): " cx "," cy)
                        sameCount := 0
                        continue
                    }
                } else {
                    sameCount := 0
                }
                MouseMove cx, cy, 0
                Sleep Random(12, 20)
                MouseMove cx + 1, cy, 0
                Click "Down"
                Sleep isStealth ? Random(28, 50) : Random(18, 30)
                Click "Up"
                lastClickX := cx, lastClickY := cy
                AddLog("Шейк клик: " cx "," cy)
                Sleep isStealth ? Random(45, 85) : Random(22, 40)
            } else {
                SetStatus((mode == 1) ? "ОЖИДАНИЕ КЛЁВА (АВТО)..." : "ШЕЙК (ПОИСК)...", "c89DCEB")
                Sleep Random(25, 40)
            }
        }
    }

    if (navActive) {
        SendEvent "{Blind}{sc02B down}"
        Sleep Random(22, 35)
        SendEvent "{Blind}{sc02B up}"
    }
    return ""
}

; ============================================================================
;   VELOCITY PD REEL ENGINE (FROM DEEPFISH / JOIX PRO, REWRITTEN IN AHK v2)
; ============================================================================
RunPrecisionReel() {
    global IsRunning, Cfg, BarRect, QpcFreq, CurrentFps, IsMouseHeld, InReelMinigame, CachedBg, ForceAbortReel
    InReelMinigame := true
    ForceAbortReel := false
    CachedBg := 0

    UpdateGameGeometry()
    kp := Float(Cfg["Kp"])
    kd := Float(Cfg["Kd"])
    velSmooth := Float(Cfg["VelSmooth"])
    stopMult := Float(Cfg["StopMult"])
    isStealth := (Integer(Cfg["StealthMode"]) == 1)

    startT := A_TickCount
    maxReelMs := 55000

    prevSampleT := 0
    prevBarX := 0.0
    prevFishX := 0.0
    barVel := 0.0
    fishVel := 0.0
    lastKnownBarW := Round(BarRect.w * 0.22)
    lastKnownFishX := BarRect.x + Round(BarRect.w / 2)
    lastKnownBarX := lastKnownFishX
    barScale := Max(0.5, BarRect.w / 760.0)

    stateChangedAt := 0
    DllCall("QueryPerformanceCounter", "Int64*", &stateChangedAt)

    missFrames := 0
    noBarFrames := 0
    frames := 0
    fpsTimer := A_TickCount

    while (IsRunning) {
        if (ForceAbortReel) {
            ForceAbortReel := false
            AddLog("Вываживание прервано (F4)")
            return false
        }
        if (A_TickCount - startT > maxReelMs) {
            AddLog("Защитный таймаут вываживания (55с)")
            return false
        }

        res := ScanBarBuffer()
        frames++
        if (A_TickCount - fpsTimer >= 500) {
            CurrentFps := Round(frames * 1000 / Max(1, A_TickCount - fpsTimer))
            frames := 0
            fpsTimer := A_TickCount
        }

        ; Track missing BAR independently — when fish is caught, the bar disappears immediately!
        if (!res.foundBar && !res.foundArrow) {
            noBarFrames++
            if (noBarFrames >= 10) {
                Sleep 120
                confirm := ScanBarBuffer()
                if (!confirm.foundBar && !confirm.foundArrow) {
                    AddLog("КОНЕЦ REEL (бар исчез за " Round((A_TickCount - startT) / 1000.0, 1) "с)")
                    return true
                }
                noBarFrames := 0
            }
        } else {
            noBarFrames := 0
        }

        if (!res.foundFish) {
            missFrames++
            if (missFrames >= 12) {
                ; Confirm minigame really ended
                Sleep 120
                confirm := ScanBarBuffer()
                if (!confirm.foundFish && !confirm.foundBar) {
                    AddLog("КОНЕЦ REEL (рыба исчезла за " Round((A_TickCount - startT) / 1000.0, 1) "с)")
                    return true
                }
                missFrames := 0
            }
            ; On brief 1-4 frame fish occlusion, keep holding toward lastKnownFishX instead of drifting blind
            if (missFrames <= 4 && res.foundBar) {
                fishX := lastKnownFishX
            } else {
                Sleep 5
                continue
            }
        } else {
            missFrames := 0
            fishX := res.fishX
            lastKnownFishX := fishX
        }

        ; Determine bar position (smooth width to prevent 1-frame jitter)
        if (res.foundBar) {
            barX := res.barCenter
            barW := Round(res.barWidth * 0.35 + lastKnownBarW * 0.65)
            lastKnownBarW := barW
            lastKnownBarX := barX
        } else if (res.foundArrow) {
            barX := res.arrowX
            barW := lastKnownBarW
            lastKnownBarX := barX
        } else {
            ; Brief bar occlusion: steer carefully using lastKnownBarX
            SetHold(fishX > lastKnownBarX)
            Sleep 6
            continue
        }

        ; Velocity tracking via QueryPerformanceCounter
        tNow := 0
        DllCall("QueryPerformanceCounter", "Int64*", &tNow)
        if (prevSampleT > 0) {
            dt := (tNow - prevSampleT) / QpcFreq
            if (dt > 0.0005) {
                rawBarVel := (barX - prevBarX) / dt
                rawFishVel := (fishX - prevFishX) / dt
                if (Abs(fishX - prevFishX) > 110) {
                    rawFishVel := 0.0
                    fishVel := 0.0
                }
                if (Abs(barX - prevBarX) > 140)
                    rawBarVel := 0.0
                barVel := velSmooth * rawBarVel + (1.0 - velSmooth) * barVel
                fishVel := velSmooth * rawFishVel + (1.0 - velSmooth) * fishVel
                prevBarX := barX
                prevFishX := fishX
                prevSampleT := tNow
            }
        } else {
            prevBarX := barX
            prevFishX := fishX
            prevSampleT := tNow
        }

        posError := barX - fishX          ; >0: bar right of fish (release); <0: bar left (hold)
        relVel := barVel - fishVel

        halfW := barW / 2.0
        barL := barX - halfW
        barR := barX + halfW
        minReach := BarRect.x + halfW * 0.85
        maxReach := (BarRect.x + BarRect.w) - halfW * 0.85
        elapsedMs := (tNow - stateChangedAt) * 1000.0 / QpcFreq
        minToggleMs := isStealth ? 12 : 6

        ; Crisp 2-zone AsphaltCake/Joix physics:
        ; Zone A (fish OUTSIDE bar): fast aggressive chase with light velocity lead (0.13s) — zero sluggishness!
        ; Zone B (fish INSIDE bar): tight stopping-distance braking + smooth center hover for Perfect Catch!
        stopDist := Abs(relVel) * (stopMult * 0.45)
        wantDown := IsMouseHeld

        if (fishX < minReach) {
            wantDown := false
        } else if (fishX > maxReach) {
            wantDown := true
        } else if (fishX < barL + 8 || fishX > barR - 8) {
            ; Fish is OUTSIDE the bar -> chase hard immediately!
            lead := Max(0.08, Min(0.20, (kd / Max(0.1, kp)) * 0.16))
            wantDown := ((posError + relVel * lead) <= 0)
        } else if (posError < -stopDist) {
            wantDown := true
        } else if (posError > stopDist) {
            wantDown := false
        } else if (Abs(posError) <= halfW * 0.38) {
            ; Fish is safely inside center of bar -> crisp micro-hover rhythm
            hoverBias := (posError / Max(1.0, halfW * 0.38)) * 18.0
            if (isStealth) {
                targetHold := 46 - hoverBias + Random(-6, 6)
                targetRel := 50 + hoverBias + Random(-6, 6)
            } else {
                targetHold := 26 - hoverBias + Random(-4, 4)
                targetRel := 30 + hoverBias + Random(-4, 4)
            }
            if (IsMouseHeld && elapsedMs >= Max(12, targetHold)) {
                wantDown := false
            } else if (!IsMouseHeld && elapsedMs >= Max(12, targetRel)) {
                wantDown := true
            }
        } else {
            ctrLook := Max(0.05, Min(0.22, (kd / Max(0.1, kp)) * 0.18))
            wantDown := ((posError + relVel * ctrLook) <= 0)
        }

        if (wantDown != IsMouseHeld && (elapsedMs >= minToggleMs || fishX < barL + 10 || fishX > barR - 10)) {
            SetHold(wantDown)
            stateChangedAt := tNow
        }

        if (Integer(Cfg["ShowOverlayHUD"])) {
            hudY := BarRect.y + BarRect.h + 18
            ToolTip "•", fishX, hudY, 13
            ToolTip (wantDown ? "▶" : "◀"), barX, hudY, 14
        }

        Sleep isStealth ? 3 : 1
    }

    return false
}

; ============================================================================
;   PRESETS & CONFIG PERSISTENCE
; ============================================================================
ApplyRodPreset(presetIdx) {
    global Cfg, edKp, edKd, edStop
    if (presetIdx == 2) {
        ; Bosses / Fast Fish
        Cfg["Kp"] := 0.78, Cfg["Kd"] := 0.58, Cfg["VelSmooth"] := 0.32, Cfg["StopMult"] := 0.24
    } else if (presetIdx == 3) {
        ; Low Control Rods
        Cfg["Kp"] := 0.68, Cfg["Kd"] := 0.56, Cfg["VelSmooth"] := 0.28, Cfg["StopMult"] := 0.32
    } else if (presetIdx == 4) {
        ; High Control Rods
        Cfg["Kp"] := 0.52, Cfg["Kd"] := 0.45, Cfg["VelSmooth"] := 0.22, Cfg["StopMult"] := 0.30
    } else {
        ; Balanced / Perfect Catch
        Cfg["Kp"] := 0.60, Cfg["Kd"] := 0.52, Cfg["VelSmooth"] := 0.28, Cfg["StopMult"] := 0.28
    }
    if IsSet(edKp) {
        edKp.Value := Format("{:.2f}", Cfg["Kp"])
        edKd.Value := Format("{:.2f}", Cfg["Kd"])
        edStop.Value := Format("{:.2f}", Cfg["StopMult"])
    }
}

LoadConfig() {
    global Cfg, ConfigFile
    if (!FileExist(ConfigFile))
        return
    for key, defVal in Cfg {
        try {
            val := IniRead(ConfigFile, "Settings", key, String(defVal))
            Cfg[key] := val
        }
    }
}

SaveConfig() {
    global Cfg, ConfigFile
    for key, val in Cfg {
        try IniWrite(String(val), ConfigFile, "Settings", key)
    }
}

; ============================================================================
;   MODERN DARK GUI (CATPPUCCIN MOCHA EDITION)
; ============================================================================
global MainGui := Gui("+AlwaysOnTop -MaximizeBox", "Fisch Ultimate v4.0")
MainGui.BackColor := "11111B"
MainGui.MarginX := 14
MainGui.MarginY := 10

; Header
MainGui.SetFont("s12 bold c89B4FA", "Segoe UI")
MainGui.Add("Text", "w330 Center", "FISCH ULTIMATE v" AppVersion)
MainGui.SetFont("s8 norm c6C7086", "Segoe UI")
MainGui.Add("Text", "w330 Center y+1", "BitBlt GDI • 2-Zone PD • Rhythm ASDF • OTA Auto-Update")

; Status Banner
MainGui.SetFont("s10 bold cFAB387", "Segoe UI")
global lblStatus := MainGui.Add("Text", "w330 h24 Center y+8 Background1E1E2E +0x200", "СТАТУС: НА ПАУЗЕ")

; Tabs
MainGui.SetFont("s9 norm cCDD6F4", "Segoe UI")
global Tabs := MainGui.Add("Tab3", "w330 h355 y+8", ["Главная", "Тюнинг", "AI (Gemini)", "Лог"])

; --- TAB 1: MAIN ---
Tabs.UseTab(1)

MainGui.SetFont("s9 bold cCDD6F4", "Segoe UI")
global lblFish := MainGui.Add("Text", "x26 y+10 w150", "Улов: 0 шт.")
global lblRate := MainGui.Add("Text", "x+10 yp w150 Right cA6E3A1", "0.0 / час")
MainGui.SetFont("s9 norm cBAC2DE", "Segoe UI")
global lblTime := MainGui.Add("Text", "x26 y+4 w150", "Время: 00:00:00")
global lblFps := MainGui.Add("Text", "x+10 yp w150 Right c89DCEB", "GDI: -- FPS")

MainGui.SetFont("s8 bold c89B4FA", "Segoe UI")
MainGui.Add("Text", "x26 y+12 w306", "Режим шейка (Shake Mode):")
MainGui.SetFont("s9 norm c11111B", "Segoe UI")
global ddlShake := MainGui.Add("DropDownList", "x26 y+3 w306 Choose" Integer(Cfg["ShakeMode"]), [
    "1. Авто-шейк (Сам видит No-Shake и кружки)",
    "2. Навигация (\ + Enter) — без движения мыши",
    "3. Визуальный клик (только кружки)",
    "4. Только No-Shake (вообще без шейка)"
])
ddlShake.OnEvent("Change", (*) => SyncGuiToCfg())

MainGui.SetFont("s8 bold c89B4FA", "Segoe UI")
MainGui.Add("Text", "x26 y+8 w306", "Пресет физики (PD-контроллер):")
MainGui.SetFont("s9 norm c11111B", "Segoe UI")
global ddlPreset := MainGui.Add("DropDownList", "x26 y+3 w306 Choose" Integer(Cfg["RodPreset"]), [
    "1. Сбалансированный (Универсал)",
    "2. Боссы / Быстрая рыба (Kraken, Megalodon)",
    "3. Низкий контроль (Carbon, Rapid, Destiny)",
    "4. Высокий контроль (Steady, Flimsy)"
])
ddlPreset.OnEvent("Change", (*) => (ApplyRodPreset(ddlPreset.Value), SyncGuiToCfg()))

MainGui.SetFont("s8 bold c89B4FA", "Segoe UI")
MainGui.Add("Text", "x26 y+8 w148", "Тема полосы:")
MainGui.Add("Text", "x+10 yp w148", "Профиль скрытности:")
MainGui.SetFont("s9 norm c11111B", "Segoe UI")
global ddlTheme := MainGui.Add("DropDownList", "x26 y+3 w148 Choose" Integer(Cfg["BarTheme"]), [
    "Авто (Любой бар)", "Обычная (Белый)", "Dark / Symphony", "Astralius / Destiny", "Свои цвета"
])
global ddlStealth := MainGui.Add("DropDownList", "x+10 yp w148 Choose" Integer(Cfg["StealthMode"]), [
    "Стелс (Легит)", "Быстрый (Соло)"
])
ddlTheme.OnEvent("Change", (*) => SyncGuiToCfg())
ddlStealth.OnEvent("Change", (*) => SyncGuiToCfg())

MainGui.SetFont("s9 norm cCDD6F4", "Segoe UI")
global chkBreaks := MainGui.Add("Checkbox", "x26 y+8 w150 Checked" Integer(Cfg["EnableBreaks"]), "Умные перерывы")
global chkAntiAFK := MainGui.Add("Checkbox", "x+10 yp w150 Checked" Integer(Cfg["EnableAntiAFK"]), "Плавный Анти-AFK")
global chkHUD := MainGui.Add("Checkbox", "x26 y+4 w150 Checked" Integer(Cfg["ShowOverlayHUD"]), "Экранный HUD")
global chkTop := MainGui.Add("Checkbox", "x+10 yp w150 Checked" Integer(Cfg["AlwaysOnTop"]), "Поверх окон")
global chkRhythm := MainGui.Add("Checkbox", "x26 y+4 w300 Checked" Integer(Cfg["EnableRhythm"]) " cCBA6F7", "Авто ритм-мини-игра (A S D F)")
chkBreaks.OnEvent("Click", (*) => SyncGuiToCfg())
chkAntiAFK.OnEvent("Click", (*) => SyncGuiToCfg())
chkHUD.OnEvent("Click", (*) => SyncGuiToCfg())
chkTop.OnEvent("Click", (*) => (MainGui.Opt((chkTop.Value ? "+" : "-") "AlwaysOnTop"), SyncGuiToCfg()))
chkRhythm.OnEvent("Click", (*) => SyncGuiToCfg())

; --- TAB 2: TUNING & COLORS ---
Tabs.UseTab(2)

MainGui.SetFont("s8 bold c89B4FA", "Segoe UI")
MainGui.Add("Text", "x26 y+10 w148", "Сила заброса (мс):")
MainGui.Add("Text", "x+10 yp w148", "Таймаут клёва (сек):")
MainGui.SetFont("s9 norm c11111B", "Consolas")
global edCast := MainGui.Add("Edit", "x26 y+3 w148 Number", Cfg["CastMs"])
global edTimeout := MainGui.Add("Edit", "x+10 yp w148 Number", Cfg["BiteTimeoutSec"])

MainGui.SetFont("s8 bold c89B4FA", "Segoe UI")
MainGui.Add("Text", "x26 y+8 w96", "PD Kp:")
MainGui.Add("Text", "x+9 yp w96", "PD Kd:")
MainGui.Add("Text", "x+9 yp w96", "StopMult:")
MainGui.SetFont("s9 norm c11111B", "Consolas")
global edKp := MainGui.Add("Edit", "x26 y+3 w96", Format("{:.2f}", Float(Cfg["Kp"])))
global edKd := MainGui.Add("Edit", "x+9 yp w96", Format("{:.2f}", Float(Cfg["Kd"])))
global edStop := MainGui.Add("Edit", "x+9 yp w96", Format("{:.2f}", Float(Cfg["StopMult"])))

MainGui.SetFont("s8 bold c89B4FA", "Segoe UI")
MainGui.Add("Text", "x26 y+8 w148", "Перерыв каждые N рыб:")
MainGui.SetFont("s9 norm c11111B", "Consolas")
global edBreakEvery := MainGui.Add("Edit", "x26 y+3 w148 Number", Cfg["BreakEvery"])

MainGui.SetFont("s8 bold cCBA6F7", "Segoe UI")
MainGui.Add("Text", "x26 y+10 w148", "Свой цвет рыбы (HEX):")
MainGui.Add("Text", "x+10 yp w148", "Свой цвет бара (HEX):")
MainGui.SetFont("s9 norm c11111B", "Consolas")
global edFishHex := MainGui.Add("Edit", "x26 y+3 w148 Uppercase", Cfg["CustomFishHex"])
global edBarHex := MainGui.Add("Edit", "x+10 yp w148 Uppercase", Cfg["CustomBarHex"])

MainGui.SetFont("s9 bold c11111B", "Segoe UI")
btnSaveTune := MainGui.Add("Button", "x26 y+12 w148 h28", "Сохранить настройки")
btnTestZone := MainGui.Add("Button", "x+10 yp w148 h28", "Показать зону (3с)")
btnPipette := MainGui.Add("Button", "x26 y+8 w306 h26", "Пипетка цвета под курсором (F8)")
btnSaveTune.OnEvent("Click", (*) => (SyncGuiToCfg(), AddLog("Настройки сохранены")))
btnTestZone.OnEvent("Click", (*) => ShowZonePreview())
btnPipette.OnEvent("Click", (*) => InspectPixelUnderMouse())

; --- TAB 3: AI (GEMINI) ---
Tabs.UseTab(3)

MainGui.SetFont("s8 bold cCBA6F7", "Segoe UI")
MainGui.Add("Text", "x26 y+10 w306", "Gemini API Key (хранится только локально в config.ini):")
MainGui.SetFont("s9 norm c11111B", "Consolas")
global edGeminiKey := MainGui.Add("Edit", "x26 y+3 w306 Password", Cfg["GeminiApiKey"])
edGeminiKey.OnEvent("Change", (*) => SyncGuiToCfg())

MainGui.SetFont("s8 bold c89B4FA", "Segoe UI")
MainGui.Add("Text", "x26 y+8 w306", "Модель Gemini:")
MainGui.SetFont("s9 norm c11111B", "Segoe UI")
modelChoice := (Cfg["GeminiModel"] == "gemini-2.5-flash-lite") ? 2 : 1
global ddlGeminiModel := MainGui.Add("DropDownList", "x26 y+3 w306 Choose" modelChoice, [
    "gemini-2.5-flash (Умная + Vision)",
    "gemini-2.5-flash-lite (Максимальная скорость)"
])
ddlGeminiModel.OnEvent("Change", (*) => SyncGuiToCfg())

MainGui.SetFont("s9 bold c11111B", "Segoe UI")
btnAiCalib := MainGui.Add("Button", "x26 y+10 w306 h28", "AI Калибровка удочки по экрану (F10)")
btnAiCoach := MainGui.Add("Button", "x26 y+6 w306 h28", "AI Анализ логов и авто-тюнинг PD")
btnAiCalib.OnEvent("Click", (*) => RunGeminiVisionCalibrate())
btnAiCoach.OnEvent("Click", (*) => RunGeminiLogCoach())

MainGui.SetFont("s8 bold cA6E3A1", "Segoe UI")
MainGui.Add("Text", "x26 y+8 w306", "Ответ Gemini AI:")
MainGui.SetFont("s8 norm cCDD6F4", "Segoe UI")
global edAiOut := MainGui.Add("Edit", "x26 y+3 w306 h118 ReadOnly Multi Background181825", "Нажми F10 во время мини-игры — Gemini проанализирует полосу и сам подберёт цвета и физику, или нажми «AI Анализ логов».")

; --- TAB 4: HOTKEYS & LOG ---
Tabs.UseTab(4)

MainGui.SetFont("s9 bold cA6E3A1", "Segoe UI")
MainGui.Add("Text", "x26 y+10 w306", "Горячие клавиши (без конфликтов):")
MainGui.SetFont("s9 norm cCDD6F4", "Consolas")
MainGui.Add("Text", "x26 y+4 w306", "F1 / Numpad1 — Старт / Пауза`nF2           — Показать / поднять окно`nF3           — Перезагрузить скрипт`nF4           — Сброс позы удочки (1 -> 1)`nF8 / F9      — Пипетка / Тест детектора`nF10          — AI Калибровка (Gemini Vision)`nF12          — Полный выход")

MainGui.SetFont("s8 bold c89B4FA", "Segoe UI")
MainGui.Add("Text", "x26 y+10 w95", "Лог событий:")
MainGui.SetFont("s8 bold c11111B", "Segoe UI")
btnCheckUpd := MainGui.Add("Button", "x+6 yp-3 w100 h20", "Обновления")
btnOpenLog := MainGui.Add("Button", "x+6 yp w99 h20", "debug.log")
btnCheckUpd.OnEvent("Click", (*) => CheckForUpdates(false))
btnOpenLog.OnEvent("Click", (*) => (FileExist(LogFile) ? Run('notepad.exe "' LogFile '"') : MsgBox("Файл debug.log пока пуст.", "Лог")))
MainGui.SetFont("s8 norm cBAC2DE", "Consolas")
global edLog := MainGui.Add("Edit", "x26 y+4 w306 h168 ReadOnly Multi -Wrap Background181825", "")

Tabs.UseTab()

; Bottom Action Bar
MainGui.SetFont("s10 bold c11111B", "Segoe UI")
global btnStart := MainGui.Add("Button", "w330 h36 y+10 Default", "СТАРТ МАКРОСА (F1)")
btnStart.OnEvent("Click", (*) => ToggleMacro())

MainGui.SetFont("s9 norm c11111B", "Segoe UI")
btnResetPose := MainGui.Add("Button", "w105 h26 y+6", "Сброс (F4)")
btnResetStat := MainGui.Add("Button", "x+7 yp w106 h26", "Сброс статы")
btnExit := MainGui.Add("Button", "x+7 yp w105 h26", "Выход (F12)")
btnResetPose.OnEvent("Click", (*) => ResetPose())
btnResetStat.OnEvent("Click", (*) => ResetStats())
btnExit.OnEvent("Click", (*) => ExitClean())

MainGui.OnEvent("Close", (*) => ExitClean())

if (!Integer(Cfg["AlwaysOnTop"]))
    MainGui.Opt("-AlwaysOnTop")

ShowMainWindow() {
    global MainGui
    MonitorGetWorkArea(, &wl, &wt, &wr, &wb)
    winX := Max(wl + 20, wr - 400)
    winY := Max(wt + 20, wt + 40)
    MainGui.Show(Format("x{1} y{2}", winX, winY))
    try WinActivate("ahk_id " MainGui.Hwnd)
}

A_TrayMenu.Insert("1&", "Показать окно (F2)", (*) => ShowMainWindow())
A_TrayMenu.Default := "Показать окно (F2)"
ShowMainWindow()

AddLog("Fisch Ultimate v" AppVersion " готов (" A_ScreenWidth "x" A_ScreenHeight ")")
SetTimer UpdateTelemetryUI, 1000
SetTimer () => CheckForUpdates(true), -3000

; ============================================================================
;   OTA AUTO-UPDATER (OVER-THE-AIR UPDATES FROM GITHUB)
; ============================================================================
VersionIsNewer(remoteVer, localVer) {
    rParts := StrSplit(remoteVer, ".")
    lParts := StrSplit(localVer, ".")
    Loop Max(rParts.Length, lParts.Length) {
        rv := (A_Index <= rParts.Length && IsInteger(rParts[A_Index])) ? Integer(rParts[A_Index]) : 0
        lv := (A_Index <= lParts.Length && IsInteger(lParts[A_Index])) ? Integer(lParts[A_Index]) : 0
        if (rv > lv)
            return true
        if (rv < lv)
            return false
    }
    return false
}

CheckForUpdates(silent := true) {
    global AppVersion, UpdateManifestUrl
    try {
        whr := ComObject("WinHttp.WinHttpRequest.5.1")
        whr.SetTimeouts(2500, 2500, 3000, 4000)
        whr.Open("GET", UpdateManifestUrl "?t=" A_TickCount, false)
        whr.SetRequestHeader("Cache-Control", "no-cache")
        whr.Send()
        if (whr.Status != 200) {
            if (!silent)
                MsgBox("Не удалось проверить обновления (HTTP " whr.Status ").", "OTA Обновление", "Icon!")
            return
        }
        body := whr.ResponseText
        if !RegExMatch(body, '"version"\s*:\s*"([^"]+)"', &mVer) {
            if (!silent)
                MsgBox("Некорректный формат version.json.", "OTA Обновление", "Icon!")
            return
        }
        remoteVer := Trim(mVer[1])
        notes := RegExMatch(body, '"notes"\s*:\s*"([^"]*)"', &mNotes) ? mNotes[1] : ""
        exeUrl := RegExMatch(body, '"exe_url"\s*:\s*"([^"]+)"', &mExe) ? mExe[1] : ""
        ahkUrl := RegExMatch(body, '"ahk_url"\s*:\s*"([^"]+)"', &mAhk) ? mAhk[1] : ""

        if !VersionIsNewer(remoteVer, AppVersion) {
            if (!silent)
                MsgBox("У тебя уже установлена последняя версия v" AppVersion ".", "OTA Обновление", "Iconi")
            return
        }

        AddLog("Доступно OTA обновление v" remoteVer "!")
        dlUrl := A_IsCompiled ? exeUrl : ahkUrl
        if (dlUrl == "") {
            if (!silent)
                MsgBox("Вышла v" remoteVer ", но ссылка для скачивания не указана.", "OTA Обновление", "Icon!")
            return
        }

        msg := "Доступно обновление Fisch Ultimate v" remoteVer " (текущая v" AppVersion ")!"
        if (notes != "")
            msg .= "`n`nЧто нового: " notes
        msg .= "`n`nСкачать и установить автоматически прямо сейчас?"
        ans := MsgBox(msg, "Обновление по воздуху", "YesNo Iconi")
        if (ans == "Yes")
            ApplyOtaUpdate(dlUrl, remoteVer)
    } catch as err {
        if (!silent)
            MsgBox("Ошибка проверки обновлений: " err.Message, "OTA Обновление", "Iconx")
    }
}

ApplyOtaUpdate(downloadUrl, newVer) {
    global IsRunning
    IsRunning := false
    ForceReleaseAll()
    SetStatus("ЗАГРУЗКА ОБНОВЛЕНИЯ v" newVer "...", "c89B4FA")
    AddLog("Скачиваю v" newVer "...")

    try {
        if (A_IsCompiled) {
            tmpExe := A_ScriptDir "\FischUltimate_update.exe"
            Download(downloadUrl, tmpExe)
            if (!FileExist(tmpExe) || FileGetSize(tmpExe) < 100000)
                throw Error("Скачанный файл повреждён или слишком мал.")

            batPath := A_Temp "\fisch_ota_swap.bat"
            batContent := "@echo off`r`n"
                . "timeout /t 2 /nobreak >nul`r`n"
                . "move /y `"" tmpExe "`" `"" A_ScriptFullPath "`" >nul`r`n"
                . "start `"`" `"" A_ScriptFullPath "`"`r`n"
                . "del `"%~f0`"`r`n"
            if FileExist(batPath)
                FileDelete(batPath)
            FileAppend(batContent, batPath, "CP0")
            Run('"' batPath '"',, "Hide")
            ExitClean()
        } else {
            tmpAhk := A_ScriptDir "\FischUltimate_update.ahk"
            Download(downloadUrl, tmpAhk)
            if (!FileExist(tmpAhk) || FileGetSize(tmpAhk) < 5000)
                throw Error("Скачанный .ahk файл повреждён.")
            FileMove(tmpAhk, A_ScriptFullPath, 1)
            AddLog("Обновлено до v" newVer ", перезапуск...")
            Reload()
        }
    } catch as err {
        AddLog("Ошибка OTA: " err.Message)
        MsgBox("Не удалось установить обновление: " err.Message, "Ошибка OTA", "Iconx")
    }
}

; ============================================================================
;   GUI & TELEMETRY HELPERS
; ============================================================================
SyncGuiToCfg() {
    global Cfg, ddlShake, ddlPreset, ddlTheme, ddlStealth, chkBreaks, chkAntiAFK, chkHUD, chkTop, chkRhythm
    global edCast, edTimeout, edKp, edKd, edStop, edBreakEvery, edFishHex, edBarHex, edGeminiKey, ddlGeminiModel

    Cfg["ShakeMode"] := ddlShake.Value
    Cfg["RodPreset"] := ddlPreset.Value
    Cfg["BarTheme"] := ddlTheme.Value
    Cfg["StealthMode"] := ddlStealth.Value
    Cfg["EnableBreaks"] := chkBreaks.Value
    Cfg["EnableAntiAFK"] := chkAntiAFK.Value
    Cfg["EnableRhythm"] := chkRhythm.Value
    Cfg["ShowOverlayHUD"] := chkHUD.Value
    Cfg["AlwaysOnTop"] := chkTop.Value

    try Cfg["CastMs"] := Max(400, Min(1500, Integer(edCast.Value)))
    try Cfg["BiteTimeoutSec"] := Max(8, Min(60, Integer(edTimeout.Value)))
    try Cfg["Kp"] := Max(0.10, Min(2.50, Float(StrReplace(edKp.Value, ",", "."))))
    try Cfg["Kd"] := Max(0.05, Min(1.50, Float(StrReplace(edKd.Value, ",", "."))))
    try Cfg["StopMult"] := Max(0.02, Min(1.00, Float(StrReplace(edStop.Value, ",", "."))))
    try Cfg["BreakEvery"] := Max(0, Min(200, Integer(edBreakEvery.Value)))
    Cfg["CustomFishHex"] := RegExReplace(Trim(edFishHex.Value), "^(0x|#)", "")
    Cfg["CustomBarHex"] := RegExReplace(Trim(edBarHex.Value), "^(0x|#)", "")
    Cfg["GeminiApiKey"] := Trim(edGeminiKey.Value)
    Cfg["GeminiModel"] := (ddlGeminiModel.Value == 2) ? "gemini-2.5-flash-lite" : "gemini-2.5-flash"

    SaveConfig()
}

SetStatus(text, color := "cCDD6F4") {
    global lblStatus, CurrentState
    CurrentState := text
    lblStatus.Text := "СТАТУС: " text
    lblStatus.Opt(color)
}

AddLog(msg) {
    global LogLines, edLog, LogFile
    stamp := FormatTime(, "HH:mm:ss")
    entry := "[" stamp "] " msg
    LogLines.Push(entry)
    if (LogLines.Length > 50)
        LogLines.RemoveAt(1)
    out := ""
    for line in LogLines
        out .= line "`r`n"
    if IsSet(edLog)
        edLog.Value := out
    try {
        if (FileExist(LogFile) && FileGetSize(LogFile) > 200000)
            FileDelete(LogFile)
        FileAppend(entry "`r`n", LogFile, "UTF-8")
    }
}

UpdateTelemetryUI() {
    global IsRunning, SessionStart, FishCount, CurrentFps, Cfg
    global lblFish, lblRate, lblTime, lblFps

    lblFish.Text := "Улов: " FishCount " шт."
    lblFps.Text := IsRunning ? ("GDI: " CurrentFps " FPS") : "GDI: -- FPS"

    if (SessionStart > 0 && IsRunning) {
        sec := Max(1, Round((A_TickCount - SessionStart) / 1000))
        hh := sec // 3600
        mm := Mod(sec, 3600) // 60
        ss := Mod(sec, 60)
        lblTime.Text := Format("Время: {1:02}:{2:02}:{3:02}", hh, mm, ss)
        rate := (FishCount * 3600.0) / sec
        lblRate.Text := Format("{:.1f} / час", rate)

        if (Integer(Cfg["ShowOverlayHUD"])) {
            ToolTip Format("Fisch Ultimate v4.0 | {1:02}:{2:02}:{3:02}`nУлов: {4} ({5:.1f}/ч) | {6}", hh, mm, ss, FishCount, rate, CurrentState), 20, 20, 1
        } else {
            ClearOverlayHUD()
        }
    }
}

ClearOverlayHUD() {
    for idx in [1, 13, 14]
        ToolTip "",,, idx
}

; Visual border overlay showing exact BarRect and ShakeRect for 3 seconds
ShowZonePreview() {
    global BarRect, ShakeRect
    UpdateGameGeometry()

    ovBar := Gui("+AlwaysOnTop -Caption +ToolWindow +E0x20")
    ovBar.BackColor := "00FF88"
    WinSetTransparent 85, ovBar
    ovBar.Show(Format("x{1} y{2} w{3} h{4} NA", BarRect.x, BarRect.y, BarRect.w, BarRect.h))

    ovShake := Gui("+AlwaysOnTop -Caption +ToolWindow +E0x20")
    ovShake.BackColor := "89B4FA"
    WinSetTransparent 45, ovShake
    ovShake.Show(Format("x{1} y{2} w{3} h{4} NA", ShakeRect.x, ShakeRect.y, ShakeRect.w, ShakeRect.h))

    AddLog(Format("Зона полосы: {1},{2} ({3}x{4})", BarRect.x, BarRect.y, BarRect.w, BarRect.h))
    SetTimer () => (ovBar.Destroy(), ovShake.Destroy()), -3000
}

InspectPixelUnderMouse() {
    global BarRect
    UpdateGameGeometry()
    MouseGetPos(&mx, &my)
    c := PixelGetColor(mx, my)
    hex := Format("{:06X}", c & 0xFFFFFF)
    A_Clipboard := hex
    ToolTip Format("Курсор: X={1}, Y={2}`nЦвет: 0x{3} (скопирован в буфер)`nПолоса: X={4}..{5}, Y={6}..{7}", mx, my, hex, BarRect.x, BarRect.x + BarRect.w, BarRect.y, BarRect.y + BarRect.h), mx + 16, my + 16, 10
    AddLog("Пипетка: 0x" hex " @ " mx "," my)
    SetTimer () => ToolTip("",,, 10), -4500
}

; ============================================================================
;   CONTROLS & HOTKEYS
; ============================================================================
ToggleMacro() {
    global IsRunning, SessionStart, NextBreakAt, Cfg, btnStart
    SyncGuiToCfg()
    IsRunning := !IsRunning

    if (IsRunning) {
        if (SessionStart == 0)
            SessionStart := A_TickCount
        breakEvery := Integer(Cfg["BreakEvery"])
        NextBreakAt := FishCount + Max(5, breakEvery + Random(-2, 3))

        SoundBeep 880, 90
        SoundBeep 1180, 110
        SetStatus("АКТИВЕН", "cA6E3A1")
        btnStart.Text := "ПАУЗА (F1)"

        if WinExist("ahk_exe RobloxPlayerBeta.exe") {
            WinActivate "ahk_exe RobloxPlayerBeta.exe"
            Sleep 220
        }
        SetTimer RunFishingLoop, -40
    } else {
        ForceReleaseAll()
        ClearOverlayHUD()
        SoundBeep 420, 150
        SetStatus("НА ПАУЗЕ", "cFAB387")
        btnStart.Text := "СТАРТ МАКРОСА (F1)"
        AddLog("Пауза")
    }
}

ResetPose() {
    global ForceAbortReel
    ForceAbortReel := true
    ForceReleaseAll()
    Sleep 45
    SendEvent "{Blind}{1 down}"
    Sleep Random(30, 50)
    SendEvent "{Blind}{1 up}"
    Sleep Random(260, 340)
    SendEvent "{Blind}{1 down}"
    Sleep Random(30, 50)
    SendEvent "{Blind}{1 up}"
    AddLog("Сброс позы удочки (F4)")
}

ResetStats() {
    global FishCount, SessionStart, IsRunning, lblFish, lblRate, lblTime
    FishCount := 0
    SessionStart := IsRunning ? A_TickCount : 0
    lblFish.Text := "Улов: 0 шт."
    lblRate.Text := "0.0 / час"
    lblTime.Text := "Время: 00:00:00"
    AddLog("Статистика сброшена")
}

ExitClean() {
    global IsRunning, BarCap, ShakeCap, RhythmCap
    IsRunning := false
    ForceReleaseAll()
    ClearOverlayHUD()
    BarCap.Release()
    ShakeCap.Release()
    RhythmCap.Release()
    DllCall("winmm\timeEndPeriod", "UInt", 1)
    SaveConfig()
    ExitApp
}

OnError((err, mode) => (AddLog("ERROR: " err.Message " @ line " err.Line " (" err.What ")"), 0))
OnExit (*) => (ForceReleaseAll(), DllCall("winmm\timeEndPeriod", "UInt", 1))

TestLiveDetector() {
    UpdateGameGeometry()
    res := ScanBarBuffer()
    msg := Format("Тест детектора (Тема #{1}):`nРыба: {2} (X={3})`nБар:  {4} (X={5}, Ш={6}px)`nСтрелка: {7} (X={8})",
        Integer(Cfg["BarTheme"]),
        res.foundFish ? "НАЙДЕНА" : "НЕТ", res.fishX,
        res.foundBar ? "НАЙДЕН" : "НЕТ", res.barCenter, res.barWidth,
        res.foundArrow ? "ДА" : "НЕТ", res.arrowX)
    ToolTip msg, 20, 90, 11
    AddLog(Format("Тест F9: Fish={1} Bar={2} (W={3})", res.fishX, res.barCenter, res.barWidth))
    SetTimer () => ToolTip("",,, 11), -4000
}

; ============================================================================
;   GEMINI AI ENGINE (VISION ROD CALIBRATION + LOG AUTO-TUNER)
; ============================================================================
JsonEscape(str) {
    str := StrReplace(str, "\", "\\")
    str := StrReplace(str, '"', '\"')
    str := StrReplace(str, "`r", "")
    str := StrReplace(str, "`n", "\n")
    str := StrReplace(str, "`t", "\t")
    return str
}

CallGeminiAPI(promptText, base64Png := "") {
    global Cfg
    SyncGuiToCfg()
    apiKey := Trim(Cfg["GeminiApiKey"])
    if (apiKey == "")
        return { ok: false, text: "API-ключ Gemini не задан. Вставь ключ на вкладке AI (Gemini)." }

    model := Cfg["GeminiModel"]
    if (model == "")
        model := "gemini-2.5-flash"

    ; Auto-select endpoint based on key format (AQ.* = Vertex Express, AIza* = Google AI Studio)
    if (SubStr(apiKey, 1, 3) == "AQ.")
        url := "https://aiplatform.googleapis.com/v1/publishers/google/models/" model ":generateContent?key=" apiKey
    else
        url := "https://generativelanguage.googleapis.com/v1beta/models/" model ":generateContent?key=" apiKey

    partsJson := '{"text":"' JsonEscape(promptText) '"}'
    if (base64Png != "")
        partsJson .= ',{"inlineData":{"mimeType":"image/png","data":"' base64Png '"}}'

    payload := '{"contents":[{"role":"user","parts":[' partsJson ']}],"generationConfig":{"temperature":0.15,"maxOutputTokens":350}}'

    try {
        whr := ComObject("WinHttp.WinHttpRequest.5.1")
        whr.SetTimeouts(4000, 4000, 8000, 15000)
        whr.Open("POST", url, false)
        whr.SetRequestHeader("Content-Type", "application/json")
        whr.Send(payload)

        if (whr.Status != 200) {
            errBody := whr.ResponseText
            if InStr(errBody, "User location is not supported")
                return { ok: false, text: "HTTP 400: Регион заблокирован Google AI Studio. Включи VPN и повтори." }
            if (whr.Status == 403)
                return { ok: false, text: "HTTP 403: В проекте Google Cloud не включён Vertex AI / Generative API для этого ключа (или нужен ключ AIza из aistudio.google.com + VPN)." }
            return { ok: false, text: "HTTP " whr.Status ": " SubStr(errBody, 1, 220) }
        }

        resp := whr.ResponseText
        if RegExMatch(resp, '"text"\s*:\s*"((?:[^"\\]|\\.)*)"', &mTxt) {
            txt := mTxt[1]
            txt := StrReplace(txt, "\n", "`r`n")
            txt := StrReplace(txt, '\"', '"')
            txt := StrReplace(txt, "\\", "\")
            return { ok: true, text: txt }
        }
        return { ok: false, text: "Пустой ответ от Gemini." }
    } catch as err {
        return { ok: false, text: "Ошибка сети: " err.Message }
    }
}

CaptureBarRectBase64() {
    global BarRect
    UpdateGameGeometry()
    b64File := A_Temp "\fisch_bar_b64.txt"
    if FileExist(b64File)
        FileDelete(b64File)
    ps := Format(
        'Add-Type -AssemblyName System.Drawing; '
        . '$bmp = New-Object System.Drawing.Bitmap({1},{2}); '
        . '$g = [System.Drawing.Graphics]::FromImage($bmp); '
        . '$g.CopyFromScreen({3},{4},0,0,$bmp.Size); '
        . '$ms = New-Object System.IO.MemoryStream; '
        . '$bmp.Save($ms,[System.Drawing.Imaging.ImageFormat]::Png); '
        . '[System.IO.File]::WriteAllText("{5}",[Convert]::ToBase64String($ms.ToArray())); '
        . '$g.Dispose(); $bmp.Dispose(); $ms.Dispose()',
        BarRect.w, BarRect.h, BarRect.x, BarRect.y, b64File
    )
    RunWait('powershell.exe -NoProfile -WindowStyle Hidden -Command "' ps '"',, "Hide")
    if !FileExist(b64File)
        return ""
    data := Trim(FileRead(b64File))
    try FileDelete(b64File)
    return data
}

ApplyAiTuningJson(txt) {
    global Cfg, edKp, edKd, edStop, edFishHex, edBarHex, ddlTheme
    changed := []
    if RegExMatch(txt, '"kp"\s*:\s*([0-9.]+)', &mKp) {
        v := Max(0.25, Min(1.40, Float(mKp[1])))
        Cfg["Kp"] := v, edKp.Value := Format("{:.2f}", v), changed.Push("Kp=" Format("{:.2f}", v))
    }
    if RegExMatch(txt, '"kd"\s*:\s*([0-9.]+)', &mKd) {
        v := Max(0.15, Min(1.10, Float(mKd[1])))
        Cfg["Kd"] := v, edKd.Value := Format("{:.2f}", v), changed.Push("Kd=" Format("{:.2f}", v))
    }
    if RegExMatch(txt, '"stop_mult"\s*:\s*([0-9.]+)', &mSt) {
        v := Max(0.08, Min(0.60, Float(mSt[1])))
        Cfg["StopMult"] := v, edStop.Value := Format("{:.2f}", v), changed.Push("Stop=" Format("{:.2f}", v))
    }
    if RegExMatch(txt, '"fish_hex"\s*:\s*"#?([0-9A-Fa-f]{6})"', &mFh) {
        Cfg["CustomFishHex"] := StrUpper(mFh[1]), edFishHex.Value := Cfg["CustomFishHex"], changed.Push("Fish=#" Cfg["CustomFishHex"])
    }
    if RegExMatch(txt, '"bar_hex"\s*:\s*"#?([0-9A-Fa-f]{6})"', &mBh) {
        Cfg["CustomBarHex"] := StrUpper(mBh[1]), edBarHex.Value := Cfg["CustomBarHex"], changed.Push("Bar=#" Cfg["CustomBarHex"])
    }
    if RegExMatch(txt, '"theme"\s*:\s*([1-5])', &mTh) {
        t := Integer(mTh[1])
        Cfg["BarTheme"] := t, ddlTheme.Choose(t), changed.Push("Theme=" t)
    }
    if (changed.Length > 0)
        SaveConfig()
    return changed
}

RunGeminiVisionCalibrate() {
    global edAiOut
    edAiOut.Value := "Снимаю полосу и отправляю в Gemini Vision..."
    AddLog("AI (F10): запуск Vision-калибровки")
    b64 := CaptureBarRectBase64()
    if (b64 == "") {
        edAiOut.Value := "Не удалось снять скриншот полосы."
        return
    }
    prompt := "You are calibrating a Roblox Fisch fishing bar detector. Analyze this screenshot of the fishing minigame bar. "
        . "Identify the fish needle/icon color (hex RRGGBB), the player control bar color (hex RRGGBB), and optimal PD controller gains for Perfect Catch. "
        . "Reply ONLY with compact JSON: "
        . '{"fish_hex":"RRGGBB","bar_hex":"RRGGBB","theme":1,"kp":0.60,"kd":0.52,"stop_mult":0.28,"summary":"short Russian explanation"}'
        . " (theme: 1=Auto, 2=Standard White, 3=Dark/Symphony, 4=Astralius, 5=Custom colors)."
    res := CallGeminiAPI(prompt, b64)
    if (!res.ok) {
        edAiOut.Value := res.text
        AddLog("AI ошибка: " SubStr(res.text, 1, 80))
        return
    }
    changed := ApplyAiTuningJson(res.text)
    summary := RegExMatch(res.text, '"summary"\s*:\s*"([^"]+)"', &mSum) ? mSum[1] : res.text
    outMsg := summary
    if (changed.Length > 0) {
        list := ""
        for item in changed
            list .= (list ? ", " : "") item
        outMsg := "Применено: " list "`r`n`r`n" summary
        AddLog("AI применил: " list)
    }
    edAiOut.Value := outMsg
}

RunGeminiLogCoach() {
    global edAiOut, LogFile, Cfg
    edAiOut.Value := "Анализирую debug.log через Gemini..."
    logTail := "(лог пуст)"
    if FileExist(LogFile) {
        raw := FileRead(LogFile, "UTF-8")
        lines := StrSplit(raw, "`n", "`r")
        startIdx := Max(1, lines.Length - 35)
        logTail := ""
        Loop (lines.Length - startIdx + 1) {
            ln := lines[startIdx + A_Index - 1]
            if (ln != "")
                logTail .= ln "`n"
        }
    }
    prompt := Format(
        "Analyze this Roblox Fisch macro log and current settings (Kp={1}, Kd={2}, StopMult={3}, ShakeMode={4}, BarTheme={5}). "
        . "Suggest exact improved numeric values for better Perfect Catch rate. "
        . 'Reply ONLY with compact JSON: {"kp":0.62,"kd":0.54,"stop_mult":0.26,"summary":"2 short Russian sentences explaining what was fixed"}.'
        . "`nLog:`n{6}",
        Cfg["Kp"], Cfg["Kd"], Cfg["StopMult"], Cfg["ShakeMode"], Cfg["BarTheme"], logTail
    )
    res := CallGeminiAPI(prompt)
    if (!res.ok) {
        edAiOut.Value := res.text
        AddLog("AI лог-анализ: " SubStr(res.text, 1, 80))
        return
    }
    changed := ApplyAiTuningJson(res.text)
    summary := RegExMatch(res.text, '"summary"\s*:\s*"([^"]+)"', &mSum) ? mSum[1] : res.text
    outMsg := summary
    if (changed.Length > 0) {
        list := ""
        for item in changed
            list .= (list ? ", " : "") item
        outMsg := "Авто-тюнинг: " list "`r`n`r`n" summary
        AddLog("AI авто-тюнинг: " list)
    }
    edAiOut.Value := outMsg
}

*F1:: ToggleMacro()
*Numpad1:: ToggleMacro()
*F2:: ShowMainWindow()
*F3:: Reload()
*F4:: ResetPose()
*F8:: InspectPixelUnderMouse()
*F9:: TestLiveDetector()
*F10:: RunGeminiVisionCalibrate()
*F12:: ExitClean()
