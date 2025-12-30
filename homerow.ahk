#Requires AutoHotkey v2.0
#SingleInstance Force
#UseHook True
SendMode "Input"

; ============================================================
; Home Row Mods (ZMK-ish, “balanced” + hold-trigger-on-release)
;
; Your Corne mapping:
;   A hold=LWin   tap=A
;   S hold=LAlt   tap=S
;   D hold=LShift tap=D  (fast tapping term)
;   F hold=LCtrl  tap=F
;   J hold=RCtrl  tap=J
;   K hold=RShift tap=K  (fast tapping term)
;   L hold=RAlt   tap=L
;   ;(SC027 / ABNT2 Ç) hold=LWin  tap=that key
;
; Behavior:
; - quick tap: double-press within QuickTapMs forces tap
; - require prior idle: if pressed too soon after other key, forces tap
; - hold-trigger-on-release: becomes hold when ANOTHER key is pressed+released
;   while the mod-tap is still held (balanced-ish)
; - optional timeout-hold after tapping term (enabled for Shift/Ctrl only by default)
; ============================================================

; ---------- User settings ----------
global Enabled := true

global RequirePriorIdleMs := 150
global QuickTapMs := 175

global TappingTermDefault := 300
global TappingTermFast := 200

; Timeout hold (when tapping term expires, unresolved mod-tap turns into hold)
global TimeoutHold_ShiftCtrl := true
global TimeoutHold_WinAlt := false

; Toggle on/off
F12::ToggleEnabled()

; Optional: show info about next pressed key (useful to find scancodes)
^!F12::ShowNextKeyInfo()

; ---------- Internal state ----------
global ModTapCfg := Map()      ; keyId -> { keyId, mod, tapping, allowTimeoutHold }
global ModTapState := Map()    ; keyId -> { down, status, passThrough, downTick, lastReleaseTick, timerFn }

global EventQueue := []        ; queued key events while any modtap undecided: [{key,type,snap}]
global SentDown := Map()       ; key -> true/false
global KeyDownTick := Map()    ; key -> tickcount
global LastPlainKeyDownTick := 0

Init()

Init() {
    ; Home row mod-taps using SC codes (layout-agnostic physical keys)
    AddModTap("SC01E", "LWin",   TappingTermDefault) ; A
    AddModTap("SC01F", "LAlt",   TappingTermDefault) ; S
    AddModTap("SC020", "LShift", TappingTermFast)    ; D
    AddModTap("SC021", "LCtrl",  TappingTermDefault) ; F

    AddModTap("SC024", "RCtrl",  TappingTermDefault) ; J
    AddModTap("SC025", "RShift", TappingTermFast)    ; K
    AddModTap("SC026", "RAlt",   TappingTermDefault) ; L
    AddModTap("SC027", "LWin",   TappingTermDefault) ; ; (US) / Ç (ABNT2)

    InstallHotkeys()
    OnExit((*) => EmergencyReleaseAllMods())
}

AddModTap(keyId, modName, tappingTermMs) {
    global ModTapCfg, ModTapState

    ; decide if timeout-hold is allowed for this mod
    allowTimeout := false
    if (modName = "LShift" || modName = "RShift" || modName = "LCtrl" || modName = "RCtrl")
        allowTimeout := TimeoutHold_ShiftCtrl
    else if (modName = "LAlt" || modName = "RAlt" || modName = "LWin" || modName = "RWin")
        allowTimeout := TimeoutHold_WinAlt

    ModTapCfg.Set(keyId, { keyId: keyId, mod: modName, tapping: tappingTermMs, allowTimeoutHold: allowTimeout })

    ModTapState.Set(keyId, {
        down: false,
        status: "idle",          ; idle | undecided | hold
        passThrough: false,      ; forced tap passthrough (send real down/up)
        downTick: 0,
        lastReleaseTick: 0,
        timerFn: 0
    })
}

InstallHotkeys() {
    global ModTapCfg

    ; Modtap key down/up
    for keyId, cfg in ModTapCfg {
        Hotkey("*" keyId,       ModTap_Down.Bind(keyId))
        Hotkey("*" keyId " up", ModTap_Up.Bind(keyId))
    }

    ; Keys to hook while any modtap is physically held
    ; Letters/digits via key names, punctuation via scancodes (more layout-friendly).
    otherKeys := []

    ; letters (skip the ones we use as modtaps to avoid conflicts)
    for ch in StrSplit("bc e g h i m n o p q r t u v w x y z") {
        if (ch = " ")
            continue
        otherKeys.Push(ch)
    }
    ; add remaining letters except a s d f j k l
    for ch in StrSplit("abcdefghijklmnopqrstuvwxyz") {
        if (ch = "a" || ch = "s" || ch = "d" || ch = "f" || ch = "j" || ch = "k" || ch = "l")
            continue
        if !HasValue(otherKeys, ch)
            otherKeys.Push(ch)
    }

    ; digits
    for d in StrSplit("0123456789")
        otherKeys.Push(d)

    ; common keys
    otherKeys.Push("Space"), otherKeys.Push("Enter"), otherKeys.Push("Tab"), otherKeys.Push("Backspace"), otherKeys.Push("Escape")
    otherKeys.Push("Delete"), otherKeys.Push("Home"), otherKeys.Push("End"), otherKeys.Push("PgUp"), otherKeys.Push("PgDn")
    otherKeys.Push("Up"), otherKeys.Push("Down"), otherKeys.Push("Left"), otherKeys.Push("Right")

    ; function keys
    Loop 12
        otherKeys.Push("F" A_Index)

    ; punctuation by scancode (physical keys)
    ; - SC00C '-'   SC00D '='   SC01A '['   SC01B ']'   SC02B '\'
    ; - SC028 apostrophe/quote key (US)  SC033 ','  SC034 '.'  SC035 '/'
    ; - SC029 ` (backtick)
    otherKeys.Push("SC00C"), otherKeys.Push("SC00D"), otherKeys.Push("SC01A"), otherKeys.Push("SC01B"), otherKeys.Push("SC02B")
    otherKeys.Push("SC028"), otherKeys.Push("SC033"), otherKeys.Push("SC034"), otherKeys.Push("SC035"), otherKeys.Push("SC029")

    HotIf((*) => Enabled && AnyModTapPhysDown())
    for k in otherKeys {
        Hotkey("*" k,       Other_Down.Bind(k))
        Hotkey("*" k " up", Other_Up.Bind(k))
    }
    HotIf()
}

HasValue(arr, val) {
    for _, v in arr
        if (v = val)
            return true
    return false
}

; =========================
;  ModTap handlers
; =========================
ModTap_Down(keyId, *) {
    global Enabled, ModTapState, ModTapCfg, QuickTapMs, RequirePriorIdleMs, LastPlainKeyDownTick, KeyDownTick

    KeyDownTick.Set(keyId, A_TickCount)

    state := ModTapState.Get(keyId)
    cfg := ModTapCfg.Get(keyId)

    if !Enabled {
        Send "{Blind}{" keyId " down}"
        state.down := true, state.passThrough := true, state.status := "idle"
        return
    }

    state.down := true
    state.status := "undecided"
    state.passThrough := false
    state.downTick := A_TickCount

    forcedTap := false

    ; quick tap
    if (A_TickCount - state.lastReleaseTick) <= QuickTapMs
        forcedTap := true

    ; require prior idle
    if !forcedTap && (A_TickCount - LastPlainKeyDownTick) <= RequirePriorIdleMs
        forcedTap := true

    if forcedTap {
        state.passThrough := true
        state.status := "idle"
        Send "{Blind}{" keyId " down}"
        return
    }

    ; timeout-hold (optional)
    if cfg.allowTimeoutHold {
        state.timerFn := MT_Timeout.Bind(keyId)
        SetTimer(state.timerFn, -cfg.tapping)
    } else {
        state.timerFn := 0
    }
}

ModTap_Up(keyId, *) {
    global Enabled, ModTapState, ModTapCfg

    state := ModTapState.Get(keyId)
    cfg := ModTapCfg.Get(keyId)

    ; cancel timer if any
    if state.timerFn {
        SetTimer(state.timerFn, 0)
        state.timerFn := 0
    }

    ; key-up can trigger balanced holds for other modtaps
    OnAnyKeyUp(keyId)

    if !Enabled {
        Send "{Blind}{" keyId " up}"
        state.down := false, state.passThrough := false
        return
    }

    if state.passThrough {
        Send "{Blind}{" keyId " up}"
        state.down := false
        state.passThrough := false
        state.lastReleaseTick := A_TickCount
        FlushQueue()
        return
    }

    if (state.status = "hold") {
        Send "{Blind}{" cfg.mod " up}"
        state.down := false
        state.status := "idle"
        state.lastReleaseTick := A_TickCount
        FlushQueue()
        return
    }

    ; undecided => tap
    state.down := false
    state.status := "idle"
    state.lastReleaseTick := A_TickCount

    Send "{Blind}{" keyId "}"
    FlushQueue()
}

MT_Timeout(keyId) {
    global ModTapState, ModTapCfg

    ; Timer race-safe: if the key was released/canceled, do nothing.
    if !ModTapState.Has(keyId)
        return

    state := ModTapState.Get(keyId)
    if !state.down || state.status != "undecided" || state.passThrough
        return

    cfg := ModTapCfg.Get(keyId)
    if !cfg.allowTimeoutHold
        return

    ResolveHold(keyId)
    FlushQueue()
}

ResolveHold(keyId) {
    global ModTapState, ModTapCfg

    state := ModTapState.Get(keyId)
    if (state.status = "hold")
        return

    state.status := "hold"
    cfg := ModTapCfg.Get(keyId)
    Send "{Blind}{" cfg.mod " down}"
}

AnyModTapPhysDown() {
    global ModTapState
    for _, state in ModTapState
        if state.down
            return true
    return false
}

GetUndecidedSnapshot() {
    global ModTapState
    snap := []
    for keyId, state in ModTapState
        if state.down && state.status = "undecided" && !state.passThrough
            snap.Push(keyId)
    return snap
}

AllResolved(snapshot) {
    global ModTapState
    for _, mtKey in snapshot {
        state := ModTapState.Get(mtKey)
        if state.down && state.status = "undecided" && !state.passThrough
            return false
    }
    return true
}

; =========================
;  Other key handlers
; =========================
Other_Down(k, *) {
    global KeyDownTick, LastPlainKeyDownTick, EventQueue, SentDown

    KeyDownTick.Set(k, A_TickCount)
    if !IsModifierLike(k)
        LastPlainKeyDownTick := A_TickCount

    snap := GetUndecidedSnapshot()
    if snap.Length > 0 {
        ; queue until modtap(s) resolve
        EventQueue.Push({ key: k, type: "down", snap: snap })
        return
    }

    Send "{Blind}{" k " down}"
    SentDown.Set(k, true)
}

Other_Up(k, *) {
    global SentDown, EventQueue

    ; key-up can trigger balanced holds
    OnAnyKeyUp(k)

    if SentDown.Has(k) && SentDown.Get(k) {
        Send "{Blind}{" k " up}"
        SentDown.Set(k, false)
        FlushQueue()
        return
    }

    snap := GetUndecidedSnapshot()
    if snap.Length > 0 {
        EventQueue.Push({ key: k, type: "up", snap: snap })
        FlushQueue()
        return
    }

    ; fallback
    Send "{Blind}{" k "}"
    FlushQueue()
}

OnAnyKeyUp(releasedKey) {
    global ModTapState, KeyDownTick

    if !KeyDownTick.Has(releasedKey)
        return

    releasedDownTick := KeyDownTick.Get(releasedKey)

    ; “hold-trigger-on-release”: if another key was pressed after modtap down
    ; and we see its UP while modtap still down+undecided, resolve hold.
    for mtKey, state in ModTapState {
        if !state.down || state.status != "undecided" || state.passThrough
            continue

        if (releasedDownTick > state.downTick) {
            ResolveHold(mtKey)
        }
    }
}

FlushQueue() {
    global EventQueue, SentDown

    while EventQueue.Length > 0 {
        ev := EventQueue[1]
        if !AllResolved(ev.snap)
            break

        if (ev.type = "down") {
            Send "{Blind}{" ev.key " down}"
            SentDown.Set(ev.key, true)
        } else {
            if SentDown.Has(ev.key) && SentDown.Get(ev.key) {
                Send "{Blind}{" ev.key " up}"
                SentDown.Set(ev.key, false)
            } else {
                Send "{Blind}{" ev.key "}"
            }
        }
        EventQueue.RemoveAt(1)
    }
}

IsModifierLike(k) {
    ; treat these as modifiers for idle timing
    return (k = "LShift" || k = "RShift" || k = "LCtrl" || k = "RCtrl"
        || k = "LAlt" || k = "RAlt" || k = "LWin" || k = "RWin")
}

ToggleEnabled() {
    global Enabled
    Enabled := !Enabled
    if !Enabled
        EmergencyReleaseAllMods()

    ToolTip(Enabled ? "HomeRowMods: ON" : "HomeRowMods: OFF")
    SetTimer(() => ToolTip(), -800)
}

EmergencyReleaseAllMods() {
    global ModTapCfg, ModTapState
    for keyId, cfg in ModTapCfg {
        state := ModTapState.Get(keyId)
        if (state.status = "hold") {
            Send "{Blind}{" cfg.mod " up}"
            state.status := "idle"
        }
        state.down := false
        state.passThrough := false

        if state.timerFn {
            SetTimer(state.timerFn, 0)
            state.timerFn := 0
        }
    }
}

ShowNextKeyInfo() {
    ; Press Ctrl+Alt+F12, then press a key to see its vk/sc.
    ih := InputHook("L1 V")
    ih.KeyOpt("{All}", "E")
    ih.Start()
    ih.Wait()
    vk := ih.EndVK
    sc := ih.EndSC
    ToolTip("vk: " vk "  sc: " sc)
    SetTimer(() => ToolTip(), -1500)
}