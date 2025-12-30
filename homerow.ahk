#Requires AutoHotkey v2.0
#SingleInstance Force
#UseHook True
SendMode "Input"

; ============================================================
; Home Row Mods (ZMK-ish, “balanced” + hold-trigger-on-release)
;
; Corne mapping:
;   A hold=LWin   tap=A
;   S hold=LAlt   tap=S
;   D hold=LShift tap=D  (fast tapping term)
;   F hold=LCtrl  tap=F
;   J hold=RCtrl  tap=J
;   K hold=RShift tap=K  (fast tapping term)
;   L hold=RAlt   tap=L
;   SC027 (US ;) / (ABNT2 Ç) hold=LWin  tap=that key
;
; Fix included:
;   If a non-modtap key was pressed BEFORE a modtap went down, but released AFTER,
;   we may intercept only the key-up. We now send "{key up}" (not an extra tap).
; ============================================================

; ---------- User settings ----------
global Enabled := true

global RequirePriorIdleMs := 150
global QuickTapMs := 175

global TappingTermDefault := 300
global TappingTermFast := 200

; Timeout hold (tapping-term expires => unresolved modtap becomes hold)
global TimeoutHold_ShiftCtrl := true
global TimeoutHold_WinAlt := false

; Toggle on/off
F12::ToggleEnabled()

; Optional: show vk/sc for next key
^!F12::ShowNextKeyInfo()

; ---------- Internal state ----------
global ModTapCfg := Map()      ; keyId -> { keyId, mod, tapping, allowTimeoutHold }
global ModTapState := Map()    ; keyId -> { down, status, passThrough, downTick, lastReleaseTick, timerFn }

global EventQueue := []        ; queued events while any modtap undecided: [{key,type,snap}]
; SentDown map values:
;   1 = we already sent "{key down}"
;   2 = we intercepted/queued the key-down but have NOT sent it yet
global SentDown := Map()       ; key -> 1 or 2

global KeyDownTick := Map()    ; key -> tickcount (for keys we intercept)
global LastPlainKeyDownTick := 0

Init()

Init() {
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
    allowTimeout := false

    if (modName = "LShift" || modName = "RShift" || modName = "LCtrl" || modName = "RCtrl")
        allowTimeout := TimeoutHold_ShiftCtrl
    else if (modName = "LAlt" || modName = "RAlt" || modName = "LWin" || modName = "RWin")
        allowTimeout := TimeoutHold_WinAlt

    ModTapCfg.Set(keyId, { keyId: keyId, mod: modName, tapping: tappingTermMs, allowTimeoutHold: allowTimeout })
    ModTapState.Set(keyId, {
        down: false,
        status: "idle",          ; idle | undecided | hold
        passThrough: false,      ; forced tap passthrough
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

    otherKeys := []

    ; letters except a s d f j k l (those are modtap scancodes)
    for ch in StrSplit("abcdefghijklmnopqrstuvwxyz") {
        if (ch = "a" || ch = "s" || ch = "d" || ch = "f" || ch = "j" || ch = "k" || ch = "l")
            continue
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

    ; punctuation scancodes (physical keys)
    otherKeys.Push("SC00C"), otherKeys.Push("SC00D"), otherKeys.Push("SC01A"), otherKeys.Push("SC01B"), otherKeys.Push("SC02B")
    otherKeys.Push("SC028"), otherKeys.Push("SC033"), otherKeys.Push("SC034"), otherKeys.Push("SC035"), otherKeys.Push("SC029")

    HotIf((*) => Enabled && AnyModTapPhysDown())
    for k in otherKeys {
        Hotkey("*" k,       Other_Down.Bind(k))
        Hotkey("*" k " up", Other_Up.Bind(k))
    }
    HotIf()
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
    if (A_TickCount - state.lastReleaseTick) <= QuickTapMs
        forcedTap := true
    if !forcedTap && (A_TickCount - LastPlainKeyDownTick) <= RequirePriorIdleMs
        forcedTap := true

    if forcedTap {
        state.passThrough := true
        state.status := "idle"
        Send "{Blind}{" keyId " down}"
        return
    }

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

    if state.timerFn {
        SetTimer(state.timerFn, 0)
        state.timerFn := 0
    }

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

    state.down := false
    state.status := "idle"
    state.lastReleaseTick := A_TickCount

    Send "{Blind}{" keyId "}"
    FlushQueue()
}

MT_Timeout(keyId) {
    global ModTapState, ModTapCfg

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
        ; we "own" this keydown, but we delay sending until modtap resolves
        SentDown.Set(k, 2) ; queued-down
        EventQueue.Push({ key: k, type: "down", snap: snap })
        return
    }

    Send "{Blind}{" k " down}"
    SentDown.Set(k, 1)
}

Other_Up(k, *) {
    global SentDown, EventQueue

    OnAnyKeyUp(k)

    ; If we never intercepted the DOWN of this key, do NOT generate a tap.
    ; Just send the UP so Windows can release the key normally.
    if !SentDown.Has(k) {
        Send "{Blind}{" k " up}"
        FlushQueue()
        return
    }

    state := SentDown.Get(k)

    ; If the DOWN was already sent, send UP immediately
    if (state = 1) {
        Send "{Blind}{" k " up}"
        SentDown.Delete(k)
        FlushQueue()
        return
    }

    ; state = 2 means the down is queued (not sent yet) => queue the up too
    snap := GetUndecidedSnapshot()
    if snap.Length > 0 {
        EventQueue.Push({ key: k, type: "up", snap: snap })
        FlushQueue()
        return
    }

    ; If no undecided modtaps now, flush will send queued down then queued up.
    EventQueue.Push({ key: k, type: "up", snap: [] })
    FlushQueue()
}

OnAnyKeyUp(releasedKey) {
    global ModTapState, KeyDownTick
    if !KeyDownTick.Has(releasedKey)
        return

    releasedDownTick := KeyDownTick.Get(releasedKey)

    for mtKey, state in ModTapState {
        if !state.down || state.status != "undecided" || state.passThrough
            continue
        if (releasedDownTick > state.downTick)
            ResolveHold(mtKey)
    }
}

FlushQueue() {
    global EventQueue, SentDown

    while EventQueue.Length > 0 {
        ev := EventQueue[1]

        ; If this event had a snapshot, wait until those modtaps are resolved.
        if (ev.HasProp("snap") && ev.snap.Length > 0 && !AllResolved(ev.snap))
            break

        if (ev.type = "down") {
            Send "{Blind}{" ev.key " down}"
            SentDown.Set(ev.key, 1)
        } else {
            ; up
            if SentDown.Has(ev.key) && SentDown.Get(ev.key) = 1 {
                Send "{Blind}{" ev.key " up}"
                SentDown.Delete(ev.key)
            } else {
                ; If we get here, something is inconsistent; safest is to ensure key is up.
                Send "{Blind}{" ev.key " up}"
                if SentDown.Has(ev.key)
                    SentDown.Delete(ev.key)
            }
        }

        EventQueue.RemoveAt(1)
    }
}

IsModifierLike(k) {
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
    global ModTapCfg, ModTapState, SentDown, EventQueue

    ; release any held mods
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

    ; release any keys we sent down
    for k, v in SentDown {
        Send "{Blind}{" k " up}"
    }
    SentDown.Clear()
    EventQueue := []
}

ShowNextKeyInfo() {
    ih := InputHook("L1 V")
    ih.KeyOpt("{All}", "E")
    ih.Start()
    ih.Wait()
    vk := ih.EndVK
    sc := ih.EndSC
    ToolTip("vk: " vk "  sc: " sc)
    SetTimer(() => ToolTip(), -1500)
}
