#Requires AutoHotkey v2.0
#SingleInstance Force
#UseHook True
SendMode "Input"

; ============================================================
; Home Row Mods (ZMK-ish: balanced + hold-trigger-on-release)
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
; Key idea:
; - If ANY modtap is UNDECIDED, EVERYTHING after it is queued (FIFO),
;   including forced-tap home-row keys, so order is preserved.
; ============================================================

; ---------- User settings ----------
global Enabled := true

global RequirePriorIdleMs := 150   ; require-prior-idle-ms (counts any key down)
global QuickTapMs := 175           ; quick-tap-ms

global TappingTermDefault := 300
global TappingTermFast := 200

; Toggle on/off
F12::ToggleEnabled()
^!F12::ShowNextKeyInfo()

; ---------- Internal state ----------
global ModTapCfg := Map()      ; keyId -> { keyId, mod, tapping }
global ModTapState := Map()    ; keyId -> { down, status, passThrough, downTick, lastReleaseTick }

; FIFO events while blocked by undecided modtap(s)
; event = { key, type: "down"/"up"/"tap", snap: [modtapKeys...] }
global EventQueue := []

; SentDown map values:
;   1 = we already sent "{key down}" to Windows
;   2 = key down was queued (not sent yet)
global SentDown := Map()

global KeyDownTick := Map()    ; key -> tickcount (for keys we intercept on down)
global LastKeyDownTick := 0    ; for require-prior-idle (any key)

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
    OnExit((*) => EmergencyReleaseAll())
}

AddModTap(keyId, modName, tappingTermMs) {
    global ModTapCfg, ModTapState
    ModTapCfg.Set(keyId, { keyId: keyId, mod: modName, tapping: tappingTermMs })
    ModTapState.Set(keyId, {
        down: false,
        status: "idle",          ; idle | undecided | hold
        passThrough: false,      ; forced tap (normal key behavior)
        downTick: 0,
        lastReleaseTick: 0
    })
}

InstallHotkeys() {
    global ModTapCfg

    ; Modtap key down/up always active
    for keyId, cfg in ModTapCfg {
        Hotkey("*" keyId,       ModTap_Down.Bind(keyId))
        Hotkey("*" keyId " up", ModTap_Up.Bind(keyId))
    }

    ; Other keys are hooked ONLY while any modtap is physically down
    otherKeys := []

    ; letters except those home-row modtap letters (handled as scancodes above)
    for ch in StrSplit("abcdefghijklmnopqrstuvwxyz") {
        if (ch = "a" || ch = "s" || ch = "d" || ch = "f" || ch = "j" || ch = "k" || ch = "l")
            continue
        otherKeys.Push(ch)
    }

    for d in StrSplit("0123456789")
        otherKeys.Push(d)

    otherKeys.Push("Space"), otherKeys.Push("Enter"), otherKeys.Push("Tab"), otherKeys.Push("Backspace"), otherKeys.Push("Escape")
    otherKeys.Push("Delete"), otherKeys.Push("Home"), otherKeys.Push("End"), otherKeys.Push("PgUp"), otherKeys.Push("PgDn")
    otherKeys.Push("Up"), otherKeys.Push("Down"), otherKeys.Push("Left"), otherKeys.Push("Right")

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
;  Core helpers
; =========================
AnyModTapPhysDown() {
    global ModTapState
    for _, st in ModTapState
        if st.down
            return true
    return false
}

GetUndecidedSnapshot(excludeKeyId := "") {
    global ModTapState
    snap := []
    for keyId, st in ModTapState {
        if (excludeKeyId != "" && keyId = excludeKeyId)
            continue
        if st.down && st.status = "undecided" && !st.passThrough
            snap.Push(keyId)
    }
    return snap
}

AllResolved(snapshot) {
    global ModTapState
    for _, k in snapshot {
        st := ModTapState.Get(k)
        if st.down && st.status = "undecided" && !st.passThrough
            return false
    }
    return true
}

QueueEvent(key, type, snap) {
    global EventQueue
    EventQueue.Push({ key: key, type: type, snap: snap })
}

FlushQueue() {
    global EventQueue, SentDown
    while EventQueue.Length > 0 {
        ev := EventQueue[1]
        if (ev.snap.Length > 0 && !AllResolved(ev.snap))
            break

        if (ev.type = "tap") {
            Send "{Blind}{" ev.key "}"
        } else if (ev.type = "down") {
            Send "{Blind}{" ev.key " down}"
            SentDown.Set(ev.key, 1)
        } else if (ev.type = "up") {
            Send "{Blind}{" ev.key " up}"
            if SentDown.Has(ev.key)
                SentDown.Delete(ev.key)
        }

        EventQueue.RemoveAt(1)
    }
}

ResolveHold(modtapKeyId) {
    global ModTapCfg, ModTapState
    st := ModTapState.Get(modtapKeyId)
    if (st.status = "hold")
        return
    st.status := "hold"
    cfg := ModTapCfg.Get(modtapKeyId)
    Send "{Blind}{" cfg.mod " down}"
}

OnAnyKeyUp(releasedKey) {
    global ModTapState, KeyDownTick
    if !KeyDownTick.Has(releasedKey)
        return
    releasedDownTick := KeyDownTick.Get(releasedKey)

    ; balanced-ish: if another key was pressed after modtap down and is now released,
    ; we decide the modtap as HOLD.
    for mtKey, st in ModTapState {
        if !st.down || st.status != "undecided" || st.passThrough
            continue
        if (releasedDownTick > st.downTick) {
            ResolveHold(mtKey)
        }
    }
}

; =========================
;  ModTap handlers
; =========================
ModTap_Down(keyId, *) {
    global Enabled, ModTapState, ModTapCfg, QuickTapMs, RequirePriorIdleMs, KeyDownTick, LastKeyDownTick
    global SentDown

    now := A_TickCount
    KeyDownTick.Set(keyId, now)

    st := ModTapState.Get(keyId)
    cfg := ModTapCfg.Get(keyId)

    blockers := GetUndecidedSnapshot() ; other undecided modtaps pressed earlier

    st.down := true
    st.downTick := now

    if (LastKeyDownTick != 0 && (now - LastKeyDownTick) <= RequirePriorIdleMs)
        forcedIdleTap := true
    else
        forcedIdleTap := false

    ; update last keydown (any key) right away
    LastKeyDownTick := now

    if !Enabled {
        ; behave like a normal key
        Send "{Blind}{" keyId " down}"
        SentDown.Set(keyId, 1)
        st.passThrough := true
        st.status := "idle"
        return
    }

    ; quick-tap forces tap
    forcedQuickTap := ((now - st.lastReleaseTick) <= QuickTapMs)

    if (forcedIdleTap || forcedQuickTap) {
        ; forced TAP, but if there is an earlier undecided modtap, we must queue
        st.passThrough := true
        st.status := "idle"

        if (blockers.Length > 0) {
            SentDown.Set(keyId, 2)
            QueueEvent(keyId, "down", blockers)
            return
        }

        Send "{Blind}{" keyId " down}"
        SentDown.Set(keyId, 1)
        return
    }

    ; normal undecided modtap
    st.passThrough := false
    st.status := "undecided"
}

ModTap_Up(keyId, *) {
    global Enabled, ModTapState, ModTapCfg, SentDown

    st := ModTapState.Get(keyId)
    cfg := ModTapCfg.Get(keyId)

    ; allow other modtaps to decide HOLD on this release
    OnAnyKeyUp(keyId)

    if !Enabled {
        Send "{Blind}{" keyId " up}"
        if SentDown.Has(keyId)
            SentDown.Delete(keyId)
        st.down := false
        st.passThrough := false
        return
    }

    ; PASS-THROUGH (forced tap behavior)
    if st.passThrough {
        st.down := false
        st.lastReleaseTick := A_TickCount

        if !SentDown.Has(keyId) {
            ; We didn't intercept down (rare). Still release.
            Send "{Blind}{" keyId " up}"
            FlushQueue()
            return
        }

        state := SentDown.Get(keyId)
        if (state = 1) {
            Send "{Blind}{" keyId " up}"
            SentDown.Delete(keyId)
            FlushQueue()
            return
        }

        ; state = 2 => down is queued, so queue the up too
        blockers := GetUndecidedSnapshot()
        QueueEvent(keyId, "up", blockers)
        FlushQueue()
        return
    }

    ; HOLD
    if (st.status = "hold") {
        Send "{Blind}{" cfg.mod " up}"
        st.down := false
        st.status := "idle"
        st.lastReleaseTick := A_TickCount
        FlushQueue()
        return
    }

    ; TAP (undecided -> tap)
    st.down := false
    st.status := "idle"
    st.lastReleaseTick := A_TickCount

    blockers := GetUndecidedSnapshot()  ; if there is still an earlier undecided modtap, queue this tap
    if (blockers.Length > 0) {
        QueueEvent(keyId, "tap", blockers)
        FlushQueue()
        return
    }

    ; no blockers => emit tap now, then flush queued keys behind it
    Send "{Blind}{" keyId "}"
    FlushQueue()
}

; =========================
;  Other key handlers
; =========================
Other_Down(k, *) {
    global Enabled, KeyDownTick, LastKeyDownTick, RequirePriorIdleMs
    global SentDown

    now := A_TickCount
    KeyDownTick.Set(k, now)
    LastKeyDownTick := now

    if !Enabled {
        Send "{Blind}{" k " down}"
        SentDown.Set(k, 1)
        return
    }

    blockers := GetUndecidedSnapshot()
    if (blockers.Length > 0) {
        SentDown.Set(k, 2)
        QueueEvent(k, "down", blockers)
        return
    }

    Send "{Blind}{" k " down}"
    SentDown.Set(k, 1)
}

Other_Up(k, *) {
    global Enabled, SentDown

    OnAnyKeyUp(k)

    if !Enabled {
        Send "{Blind}{" k " up}"
        if SentDown.Has(k)
            SentDown.Delete(k)
        FlushQueue()
        return
    }

    ; If we never intercepted DOWN, do NOT create a tap.
    ; Just send UP to release the key cleanly.
    if !SentDown.Has(k) {
        Send "{Blind}{" k " up}"
        FlushQueue()
        return
    }

    state := SentDown.Get(k)
    if (state = 1) {
        Send "{Blind}{" k " up}"
        SentDown.Delete(k)
        FlushQueue()
        return
    }

    ; state = 2 => down is queued, so queue up as well
    blockers := GetUndecidedSnapshot()
    QueueEvent(k, "up", blockers)
    FlushQueue()
}

; =========================
;  Toggle / Emergency
; =========================
ToggleEnabled() {
    global Enabled
    Enabled := !Enabled
    if !Enabled
        EmergencyReleaseAll()

    ToolTip(Enabled ? "HomeRowMods: ON" : "HomeRowMods: OFF")
    SetTimer(() => ToolTip(), -800)
}

EmergencyReleaseAll() {
    global ModTapCfg, ModTapState, SentDown, EventQueue

    ; release held mods
    for keyId, cfg in ModTapCfg {
        st := ModTapState.Get(keyId)
        if (st.status = "hold") {
            Send "{Blind}{" cfg.mod " up}"
            st.status := "idle"
        }
        st.down := false
        st.passThrough := false
    }

    ; release any keys we might have left down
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
    ToolTip("vk: " ih.EndVK "  sc: " ih.EndSC)
    SetTimer(() => ToolTip(), -1500)
}
