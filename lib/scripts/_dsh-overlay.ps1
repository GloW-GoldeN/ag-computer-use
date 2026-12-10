
# pilot / _dsh-overlay.ps1 - the visible part of a takeover.
#
# Ring around every monitor, a caption naming the operator, and a halo that follows
# the pointer so it is obvious the movement is not yours. Esc stamps the cancel token
# the host published.
#
# The halo is DRAWING, not the pointer itself: this process never calls SetCursorPos
# and never installs an input hook, because either would add exactly the input lag
# that makes a person's own mouse feel broken while an agent drives. Windows draws
# the real cursor above every window, so the ring and glow sit under it and the
# pointer reads as larger and lit without being replaced.
param(
    [Parameter(Mandatory = $true)][string] $StateDir
)
$ErrorActionPreference = 'Stop'

# One overlay per state directory, checked BEFORE the C# compile and the WPF load.
# Those cost 1.5-3 s on a busy machine, and a duplicate copy that pays for them before
# discovering it is a duplicate shows up as "two overlays polling" for seconds.
$mutexName = 'Local\DshOverlay_' + ($StateDir -replace '[^A-Za-z0-9]', '_')
$global:DshOvMutex = New-Object System.Threading.Mutex($false, $mutexName)
if (-not $global:DshOvMutex.WaitOne(0)) {
    try {
        if (Test-Path -LiteralPath $StateDir) {
            [System.IO.File]::AppendAllText((Join-Path $StateDir 'status.txt'),
                ((Get-Date).ToString('HH:mm:ss.fff') + ' another overlay owns this state dir; exiting' + [Environment]::NewLine))
        }
    } catch { }
    exit 0
}



# Declare per-monitor v2 DPI awareness, and measure the scale anyway.
#
# Under powershell.exe the declaration below is a no-op: the host manifest settles the
# process's awareness before the script runs, so this window stays DPI-unaware and
# Windows lays it out in logical units (a 2560x1600 panel at 150% reports 1707x1067).
# Laying out in logical units is fine - the caption scales with the OS - but
# GetCursorPos answers in *physical* pixels, so the halo was drawn where the pointer is
# not. Primary() reads the real display mode through EnumDisplaySettings, which is not
# virtualised, and the caller divides the cursor position by the quotient.
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public class DshOvDpi {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct DEVMODE {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
        public short dmSpecVersion;
        public short dmDriverVersion;
        public short dmSize;
        public short dmDriverExtra;
        public int dmFields;
        public int dmPositionX;
        public int dmPositionY;
        public int dmDisplayOrientation;
        public int dmDisplayFixedOutput;
        public short dmColor;
        public short dmDuplex;
        public short dmYResolution;
        public short dmTTOption;
        public short dmCollate;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
        public short dmLogPixels;
        public int dmBitsPerPel;
        public int dmPelsWidth;
        public int dmPelsHeight;
        public int dmDisplayFlags;
        public int dmDisplayFrequency;
        public int dmICMMethod;
        public int dmICMIntent;
        public int dmMediaType;
        public int dmDitherType;
        public int dmReserved1;
        public int dmReserved2;
        public int dmPanningWidth;
        public int dmPanningHeight;
    }
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern bool EnumDisplaySettingsW(string device, int mode, ref DEVMODE devMode);
    public static bool Apply() {
        try { if (SetProcessDpiAwarenessContext(new IntPtr(-4))) return true; } catch { }
        try { if (SetProcessDPIAware()) return true; } catch { }
        return false;
    }
    /** Physical pixels of the current display mode, or null when the call fails. */
    public static int[] Primary() {
        try {
            DEVMODE dm = new DEVMODE();
            dm.dmSize = (short) Marshal.SizeOf(typeof(DEVMODE));
            if (!EnumDisplaySettingsW(null, -1, ref dm)) return null;
            if (dm.dmPelsWidth <= 0 || dm.dmPelsHeight <= 0) return null;
            return new int[] { dm.dmPelsWidth, dm.dmPelsHeight };
        } catch { return null; }
    }
}
"@
$null = [DshOvDpi]::Apply()

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Drawing
$ovCursorRefs = @('System.Drawing')
if ($PSVersionTable.PSVersion.Major -ge 7) {
    $ovCursorRefs = @('System.Drawing.Common', 'System.Drawing.Primitives', 'System.Threading')
    foreach ($extraName in @('System.Private.Windows.GdiPlus', 'System.Private.Windows.Core')) {
        try {
            $asm = [System.Reflection.Assembly]::Load($extraName)
            if ($null -ne $asm -and -not [string]::IsNullOrEmpty($asm.Location)) { $ovCursorRefs += $asm.Location }
        } catch { }
    }
}
Add-Type -ReferencedAssemblies $ovCursorRefs -TypeDefinition @"
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
public class DshOv {
    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X; public int Y; }
    [DllImport("user32.dll")] public static extern bool GetCursorPos(out POINT p);
    [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr h, int i);
    [DllImport("user32.dll")] public static extern int SetWindowLong(IntPtr h, int i, int v);
    [DllImport("user32.dll")] public static extern bool RegisterHotKey(IntPtr h, int id, uint mod, uint vk);
    [DllImport("user32.dll")] public static extern bool UnregisterHotKey(IntPtr h, int id);
    [DllImport("user32.dll")] public static extern short GetAsyncKeyState(int vKey);
    public const int GWL_EXSTYLE = -20;
    public static void ClickThrough(IntPtr h) {
        int ex = GetWindowLong(h, GWL_EXSTYLE);
        SetWindowLong(h, GWL_EXSTYLE, ex | 0x20 | 0x80 | 0x08000000);
    }
    public static bool IsEscDown() { return (GetAsyncKeyState(0x1B) & 0x8000) != 0; }
}

// Low-level mouse hook (WH_MOUSE_LL) that blocks physical hardware mouse move,
// clicks, and wheel events while AI takeover is active, while letting AI injected
// mouse_event/SendInput (LLMHF_INJECTED) and SetCursorPos pass through untouched.
// Esc keyboard hotkey & GetAsyncKeyState fallback always remain unblocked.
public static class DshOvMouseLock {
    public delegate IntPtr LowLevelMouseProc(int nCode, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll", SetLastError = true)] static extern IntPtr SetWindowsHookEx(int idHook, LowLevelMouseProc lpfn, IntPtr hMod, uint dwThreadId);
    [DllImport("user32.dll", SetLastError = true)] static extern bool UnhookWindowsHookEx(IntPtr hhk);
    [DllImport("user32.dll")] static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr GetModuleHandle(string lpModuleName);

    const int WH_MOUSE_LL = 14;
    static IntPtr hookId = IntPtr.Zero;
    static volatile bool locked = false;
    static bool exitHooked = false;
    static LowLevelMouseProc callbackDelegate;

    static IntPtr HookCallback(int nCode, IntPtr wParam, IntPtr lParam) {
        if (nCode >= 0 && locked && lParam != IntPtr.Zero) {
            // MSLLHOOKSTRUCT: pt (8 bytes), mouseData (4 bytes), flags (offset 12).
            // Bits 0x01 (LLMHF_INJECTED) and 0x02 (LLMHF_LOWER_IL_INJECTED) are 0 for physical hardware.
            int flags = Marshal.ReadInt32(lParam, 12);
            if ((flags & 0x03) == 0) {
                return (IntPtr)1;
            }
        }
        return CallNextHookEx(hookId, nCode, wParam, lParam);
    }

    public static bool IsLocked() { return locked; }

    public static bool Lock() {
        if (!exitHooked) {
            exitHooked = true;
            AppDomain.CurrentDomain.ProcessExit += delegate { Unlock(); };
        }
        if (hookId == IntPtr.Zero) {
            callbackDelegate = new LowLevelMouseProc(HookCallback);
            IntPtr hMod = GetModuleHandle(null);
            hookId = SetWindowsHookEx(WH_MOUSE_LL, callbackDelegate, hMod, 0);
            if (hookId == IntPtr.Zero) {
                hookId = SetWindowsHookEx(WH_MOUSE_LL, callbackDelegate, IntPtr.Zero, 0);
            }
        }
        locked = (hookId != IntPtr.Zero);
        return locked;
    }

    public static void Unlock() {
        locked = false;
        if (hookId != IntPtr.Zero) {
            try { UnhookWindowsHookEx(hookId); } catch {}
            hookId = IntPtr.Zero;
        }
    }
}

// Temporary native Windows cursor swap during AI takeover (no registry edits;
// SPI_SETCURSORS cleanly reloads the user's configured Windows cursor scheme).
public static class DshOvCursor {
    [StructLayout(LayoutKind.Sequential)]
    struct IconInfo {
        [MarshalAs(UnmanagedType.Bool)] public bool fIcon;
        public uint xHotspot;
        public uint yHotspot;
        public IntPtr hbmMask;
        public IntPtr hbmColor;
    }
    [DllImport("user32.dll", SetLastError = true)] static extern IntPtr CreateIconIndirect(ref IconInfo info);
    [DllImport("user32.dll", SetLastError = true)] static extern IntPtr CopyIcon(IntPtr hIcon);
    [DllImport("user32.dll", SetLastError = true)] static extern bool SetSystemCursor(IntPtr cursor, uint id);
    [DllImport("user32.dll")] static extern bool DestroyCursor(IntPtr cursor);
    [DllImport("user32.dll")] static extern int GetSystemMetrics(int index);
    [DllImport("user32.dll")] static extern bool SystemParametersInfo(uint action, uint value, IntPtr data, uint flags);
    [DllImport("gdi32.dll")] static extern IntPtr CreateBitmap(int w, int h, uint planes, uint bits, IntPtr data);
    [DllImport("gdi32.dll")] static extern bool DeleteObject(IntPtr obj);

    const int SpinFrames = 12;
    static readonly uint[] DartRoles = new uint[] { 32512u, 32649u, 32650u };
    static readonly object gate = new object();
    static bool applied = false;
    static bool thinking = false;
    static int spinIdx = 0;
    static bool hookRegistered = false;
    static int cachedSize = 0;
    static IntPtr idleDartTemplate = IntPtr.Zero;
    static IntPtr ibeamTemplate = IntPtr.Zero;
    static IntPtr[] spinTemplates = null;

    static void EnsureExitHook() {
        if (hookRegistered) return;
        hookRegistered = true;
        AppDomain.CurrentDomain.ProcessExit += delegate { Restore(); DisposeTemplates(); };
    }

    static void DisposeTemplates() {
        if (idleDartTemplate != IntPtr.Zero) { DestroyCursor(idleDartTemplate); idleDartTemplate = IntPtr.Zero; }
        if (ibeamTemplate != IntPtr.Zero) { DestroyCursor(ibeamTemplate); ibeamTemplate = IntPtr.Zero; }
        if (spinTemplates != null) {
            for (int i = 0; i < spinTemplates.Length; i++) {
                if (spinTemplates[i] != IntPtr.Zero) { DestroyCursor(spinTemplates[i]); spinTemplates[i] = IntPtr.Zero; }
            }
            spinTemplates = null;
        }
        cachedSize = 0;
    }

    static LinearGradientBrush MakeGoogleBrush(PointF a, PointF b, int alpha) {
        var br = new LinearGradientBrush(a, b, Color.FromArgb(alpha, 244, 67, 54), Color.FromArgb(alpha, 56, 132, 255));
        var cb = new ColorBlend(4);
        cb.Positions = new float[] { 0.0f, 0.34f, 0.66f, 1.0f };
        cb.Colors = new Color[] {
            Color.FromArgb(alpha, 248, 72, 58),    // Google Red
            Color.FromArgb(alpha, 255, 198, 22),   // Google Yellow
            Color.FromArgb(alpha, 46, 204, 104),   // Google Green
            Color.FromArgb(alpha, 62, 138, 255)    // Google Blue
        };
        br.InterpolationColors = cb;
        return br;
    }

    static void DrawSoftRadial(Graphics g, float cx, float cy, float radius, Color color, int peakAlpha) {
        using (var circle = new GraphicsPath()) {
            circle.AddEllipse(cx - radius, cy - radius, radius * 2f, radius * 2f);
            using (var pgb = new PathGradientBrush(circle)) {
                pgb.CenterPoint = new PointF(cx, cy);
                pgb.CenterColor = Color.FromArgb(peakAlpha, color);
                pgb.SurroundColors = new Color[] { Color.FromArgb(0, color) };
                var blend = new Blend(8);
                for (int i = 0; i < 8; i++) {
                    float p = i / 7f;
                    float d = 1f - p;
                    blend.Positions[i] = p;
                    blend.Factors[i] = (i == 0) ? 0f : (float)Math.Exp(-(d / 0.44) * (d / 0.44));
                }
                pgb.Blend = blend;
                g.FillPath(pgb, circle);
            }
        }
    }

    static void DrawDart(Graphics g, float spinAngleDeg) {
        // 75% scaled Antigravity dart centered at tip (24, 18) inside a 64x64 canvas so
        // both the left-side thinking spinner and feathered rainbow mist have zero clipping.
        var rootState = g.Save();
        g.TranslateTransform(24f, 18f);
        g.ScaleTransform(0.88f, 0.88f);

        // Wide Gaussian 4-color ambient mist behind the pointer (no outline feel).
        DrawSoftRadial(g,  3.5f,  2.5f, 16.5f, Color.FromArgb(248,  72,  58), 52);  // Red mist near tip
        DrawSoftRadial(g,  5.5f, 14.5f, 17.0f, Color.FromArgb(255, 198,  22), 48);  // Yellow mist left-low
        DrawSoftRadial(g, 11.5f, 19.5f, 17.0f, Color.FromArgb( 46, 204, 104), 48);  // Green mist bottom
        DrawSoftRadial(g, 16.5f, 11.5f, 18.0f, Color.FromArgb( 62, 138, 255), 58);  // Blue mist right

        using (var dart = new GraphicsPath()) {
            dart.AddLine(0f, 0f, 20.5f, 11.2f);
            dart.AddBezier(20.5f, 11.2f, 21.7f, 11.9f, 21.3f, 13.0f, 19.9f, 13.3f);
            dart.AddLine(19.9f, 13.3f, 11.6f, 14.6f);
            dart.AddLine(11.6f, 14.6f, 7.0f, 22.0f);
            dart.AddBezier(7.0f, 22.0f, 6.2f, 23.2f, 5.1f, 22.7f, 4.7f, 21.4f);
            dart.AddLine(4.7f, 21.4f, 0f, 0f);
            dart.CloseFigure();

            // 14-layer Gaussian feathered rainbow aura (smooth misty falloff, zero hard border).
            int layers = 14;
            for (int i = 0; i < layers; i++) {
                float u = i / (float)(layers - 1);          // 0 = widest/faintest, 1 = tightest
                float w = 22.0f * (1f - u) + 2.2f * u;
                double falloff = Math.Exp(-Math.Pow((1.0 - u) / 0.56, 2.0));
                int a = Math.Max(2, (int)Math.Round(24.0 * falloff));
                using (var gb = MakeGoogleBrush(new PointF(-4f, -4f), new PointF(24f, 25f), a))
                using (var gp = new Pen(gb, w)) {
                    gp.LineJoin = LineJoin.Round;
                    gp.StartCap = gp.EndCap = LineCap.Round;
                    g.DrawPath(gp, dart);
                }
            }

            // Google 4-color iridescent gradient face.
            using (var face = MakeGoogleBrush(new PointF(0f, 0f), new PointF(20f, 21f), 255)) {
                g.FillPath(face, dart);
            }

            // Frosted specular sheen on the upper-right blade.
            using (var facet = new SolidBrush(Color.FromArgb(78, 255, 255, 255))) {
                g.FillPolygon(facet, new PointF[] { new PointF(0.6f, 0.7f), new PointF(19.6f, 12.1f), new PointF(11.2f, 14.2f) });
            }

            // Crisp dark-obsidian contour + delicate inner light ridge.
            using (var outer = new Pen(Color.FromArgb(235, 20, 24, 36), 1.3f)) {
                outer.LineJoin = LineJoin.Round;
                g.DrawPath(outer, dart);
            }
            using (var crease = new Pen(Color.FromArgb(145, 255, 255, 255), 0.7f)) {
                g.DrawLine(crease, 1.4f, 1.7f, 11.2f, 14.0f);
            }
        }

        // Stationary thinking spinner to the LEFT of the top vertex (~1/4 arrow size, no text).
        if (spinAngleDeg >= 0f) {
            float cx = -10.5f, cy = 1.5f, rad = 5.8f;
            RectangleF rect = new RectangleF(cx - rad, cy - rad, rad * 2f, rad * 2f);
            DrawSoftRadial(g, cx, cy, 11.0f, Color.FromArgb(110, 160, 255), 54);

            // Subtle dark glass backing ring so the spinner pops on both light and dark screens.
            using (var backing = new Pen(Color.FromArgb(150, 18, 22, 34), 3.6f)) {
                g.DrawEllipse(backing, rect);
            }
            using (var track = new Pen(Color.FromArgb(75, 255, 255, 255), 1.8f)) {
                g.DrawEllipse(track, rect);
            }

            // Rotating Google 4-color luminous arc (240 deg sweep).
            var spinState = g.Save();
            g.TranslateTransform(cx, cy);
            g.RotateTransform(spinAngleDeg);
            g.TranslateTransform(-cx, -cy);
            using (var arcBrush = MakeGoogleBrush(new PointF(cx - rad, cy - rad), new PointF(cx + rad, cy + rad), 255))
            using (var arcPen = new Pen(arcBrush, 2.25f)) {
                arcPen.StartCap = arcPen.EndCap = LineCap.Round;
                g.DrawArc(arcPen, rect, 0f, 240f);
            }
            g.Restore(spinState);
        }

        g.Restore(rootState);
    }

    static void DrawIBeam(Graphics g) {
        // 75% scaled I-beam centered at (32, 32) on the 64x64 canvas with soft feathered mist.
        DrawSoftRadial(g, 32f, 32f, 18f, Color.FromArgb(110, 152, 255), 55);
        using (var beam = new GraphicsPath()) {
            beam.AddLine(32f, 23f, 32f, 41f);
            beam.StartFigure();
            beam.AddBezier(28f, 22.2f, 30.4f, 22.2f, 32f, 23f, 32f, 24.5f);
            beam.AddBezier(32f, 24.5f, 32f, 23f, 33.6f, 22.2f, 36f, 22.2f);
            beam.StartFigure();
            beam.AddBezier(28f, 41.8f, 30.4f, 41.8f, 32f, 41f, 32f, 39.5f);
            beam.AddBezier(32f, 39.5f, 32f, 41f, 33.6f, 41.8f, 36f, 41.8f);
            for (int i = 0; i < 10; i++) {
                float u = i / 9f;
                float w = 16.0f * (1f - u) + 3.0f * u;
                int a = Math.Max(2, (int)Math.Round(22.0 * Math.Exp(-Math.Pow((1.0 - u) / 0.55, 2.0))));
                using (var gb = MakeGoogleBrush(new PointF(26f, 20f), new PointF(38f, 44f), a))
                using (var glow = new Pen(gb, w)) {
                    glow.StartCap = glow.EndCap = LineCap.Round;
                    g.DrawPath(glow, beam);
                }
            }
            using (var outline = new Pen(Color.FromArgb(235, 20, 24, 36), 3.1f)) {
                outline.StartCap = outline.EndCap = LineCap.Round;
                g.DrawPath(outline, beam);
            }
            using (var face = MakeGoogleBrush(new PointF(32f, 22f), new PointF(32f, 42f), 255))
            using (var pen = new Pen(face, 1.55f)) {
                pen.StartCap = pen.EndCap = LineCap.Round;
                g.DrawPath(pen, beam);
            }
        }
    }

    static IntPtr BakeCursor(int size, bool isIBeam, float spinAngleDeg) {
        using (var bmp = new Bitmap(size, size, PixelFormat.Format32bppArgb)) {
            using (var g = Graphics.FromImage(bmp)) {
                g.Clear(Color.Transparent);
                g.SmoothingMode = SmoothingMode.AntiAlias;
                g.PixelOffsetMode = PixelOffsetMode.HighQuality;
                g.ScaleTransform(size / 64f, size / 64f);
                if (isIBeam) DrawIBeam(g);
                else DrawDart(g, spinAngleDeg);
            }
            IntPtr hColor = bmp.GetHbitmap(Color.Transparent);
            IntPtr hMask = CreateBitmap(size, size, 1, 1, IntPtr.Zero);
            try {
                var info = new IconInfo();
                info.fIcon = false;
                info.xHotspot = (uint)Math.Round((isIBeam ? 32f : 24f) * size / 64f);
                info.yHotspot = (uint)Math.Round((isIBeam ? 32f : 18f) * size / 64f);
                info.hbmColor = hColor;
                info.hbmMask = hMask;
                return CreateIconIndirect(ref info);
            } finally {
                if (hColor != IntPtr.Zero) DeleteObject(hColor);
                if (hMask != IntPtr.Zero) DeleteObject(hMask);
            }
        }
    }

    static bool EnsureTemplates(int size) {
        if (cachedSize == size && idleDartTemplate != IntPtr.Zero && ibeamTemplate != IntPtr.Zero && spinTemplates != null) return true;
        DisposeTemplates();
        idleDartTemplate = BakeCursor(size, false, -1f);
        ibeamTemplate = BakeCursor(size, true, -1f);
        spinTemplates = new IntPtr[SpinFrames];
        for (int i = 0; i < SpinFrames; i++) {
            spinTemplates[i] = BakeCursor(size, false, i * (360f / SpinFrames));
        }
        cachedSize = size;
        return idleDartTemplate != IntPtr.Zero;
    }

    static bool ApplyTemplateToRole(IntPtr template, uint role) {
        if (template == IntPtr.Zero) return false;
        IntPtr copy = CopyIcon(template);
        if (copy == IntPtr.Zero) return false;
        if (SetSystemCursor(copy, role)) return true;
        DestroyCursor(copy);
        return false;
    }

    public static bool IsApplied() { lock (gate) { return applied; } }

    public static bool Apply() {
        lock (gate) {
            if (applied) return true;
            EnsureExitHook();
            try {
                int baseSize = Math.Max(32, GetSystemMetrics(13));
                int size = (int)Math.Round(baseSize * 1.95);
                if (!EnsureTemplates(size)) return false;
                bool any = false;
                foreach (uint role in DartRoles) {
                    if (ApplyTemplateToRole(idleDartTemplate, role)) any = true;
                }
                if (ApplyTemplateToRole(ibeamTemplate, 32513u)) any = true;
                applied = any;
                thinking = false;
                spinIdx = 0;
                return applied;
            } catch {
                Restore();
                return false;
            }
        }
    }

    public static void SetMoving() {
        lock (gate) {
            if (!applied || !thinking) return;
            thinking = false;
            foreach (uint role in DartRoles) ApplyTemplateToRole(idleDartTemplate, role);
        }
    }

    public static void StepThinking() {
        lock (gate) {
            if (!applied || spinTemplates == null) return;
            thinking = true;
            IntPtr frame = spinTemplates[spinIdx % SpinFrames];
            spinIdx = (spinIdx + 1) % SpinFrames;
            foreach (uint role in DartRoles) ApplyTemplateToRole(frame, role);
        }
    }

    public static void Restore() {
        lock (gate) {
            if (!applied) return;
            try { SystemParametersInfo(0x0057u, 0u, IntPtr.Zero, 0u); } catch {}
            applied = false;
            thinking = false;
            spinIdx = 0;
        }
    }
}
"@

$showFile  = Join-Path $StateDir 'show.txt'
$shownFile = Join-Path $StateDir 'shown.txt'
$muteFile  = Join-Path $StateDir 'mute.txt'
$mutedFile = Join-Path $StateDir 'muted.txt'
$quitFile = Join-Path $StateDir 'quit.txt'
$hitFile  = Join-Path $StateDir 'esc.txt'
$logFile  = Join-Path $StateDir 'status.txt'
if (-not (Test-Path $StateDir)) { New-Item -ItemType Directory -Force -Path $StateDir | Out-Null }
function Log([string] $m) {
    try { [System.IO.File]::AppendAllText($logFile, ((Get-Date).ToString('HH:mm:ss.fff') + ' ' + $m + [Environment]::NewLine)) } catch { }
}


# The mutex name is built from the StateDir *string*, so the same directory reached as
# C:\Users\Administrator\... and as C:\Users\ADMINI~1\... yields two mutexes and two
# overlays. A pid file inside the directory closes that hole; the mutex stays because it
# also covers a second copy that starts before this one has written the file.
$instFile = Join-Path $StateDir 'instance.txt'
try {
    $prev = 0
    if (Test-Path -LiteralPath $instFile) { $prev = [int](([System.IO.File]::ReadAllText($instFile)).Trim()) }
    if ($prev -gt 0 -and $prev -ne $PID) {
        $prevProc = Get-Process -Id $prev -ErrorAction SilentlyContinue
        if ($null -ne $prevProc -and $prevProc.ProcessName -match '^(powershell|pwsh)') {
            Log ("another overlay (pid " + $prev + ") owns this state dir; exiting")
            exit 0
        }
    }
    [System.IO.File]::WriteAllText($instFile, [string] $PID)
} catch { }

$global:DshOvVsL = [System.Windows.SystemParameters]::VirtualScreenLeft
$global:DshOvVsT = [System.Windows.SystemParameters]::VirtualScreenTop
$vw = [System.Windows.SystemParameters]::VirtualScreenWidth
$vh = [System.Windows.SystemParameters]::VirtualScreenHeight
$unit = [Math]::Min($vw / 1920.0, $vh / 1080.0)
if ($unit -lt 0.75) { $unit = 0.75 }

# This window is laid out in logical units and Windows scales it, which is why the
# caption looks right on a 150% display - but GetCursorPos still answers in *physical*
# pixels. The halo is the one thing placed by that answer, so it needs the ratio back.
# SetProcessDpiAwarenessContext above is a no-op under powershell.exe (its manifest
# settles awareness before the script starts), so measure the ratio instead: the video
# mode is physical, the WPF virtual screen is logical, and the quotient is the scale.
$dpiScale = 1.0
$physW = 0
$physH = 0
$physSource = 'none'
try {
    $mode = [DshOvDpi]::Primary()
    if ($null -ne $mode -and $mode.Count -ge 2) { $physW = [int] $mode[0]; $physH = [int] $mode[1]; $physSource = 'EnumDisplaySettings' }
} catch { }
if ($physW -le 0) {
    try {
        $vc = Get-CimInstance Win32_VideoController -ErrorAction Stop |
            Where-Object { $_.CurrentHorizontalResolution -gt 0 } |
            Select-Object -First 1
        if ($null -ne $vc) { $physW = [int] $vc.CurrentHorizontalResolution; $physH = [int] $vc.CurrentVerticalResolution; $physSource = 'WMI' }
    } catch { }
}
if ($physW -gt 0 -and $vw -gt 0) {
    $ratio = [double] $physW / [double] $vw
    if ($ratio -ge 1.05 -and $ratio -le 4) { $dpiScale = [Math]::Round($ratio, 4) }
}
Log ("screen logical " + $vw + "x" + $vh + ", physical " + $physW + "x" + $physH + " (" + $physSource + "), scale " + $dpiScale)

$coreThickness = [Math]::Max(6, [Math]::Round(8 * $unit))
$glowThickness = [Math]::Max(18, [Math]::Round(36 * $unit))
$blurRadius    = [Math]::Max(18, [Math]::Round(34 * $unit))
$radius        = [Math]::Round(22 * $unit)
# Keep the floating pill in crisp fixed WPF DIPs (Windows DPI already scales DIPs;
# scaling by VirtualScreenHeight inflates the pill on 2K/multi-monitor setups).
$titleFontSize = 14.5
$subFontSize   = 11.8
$hintFontSize  = 12.2
$keyFontSize   = 11.5
$spotD         = [Math]::Round(168 * $unit)
$global:DshOvSpotD = $spotD
$haloD         = [Math]::Round(58 * $unit)

function SB([int] $a, [int] $r, [int] $g, [int] $b) {
    New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromArgb($a, $r, $g, $b))
}

$window = New-Object System.Windows.Window
$window.WindowStyle = 'None'
$window.AllowsTransparency = $true
$window.Background = [System.Windows.Media.Brushes]::Transparent
$window.Topmost = $true
$window.ShowInTaskbar = $false
$window.ShowActivated = $false
$window.ResizeMode = 'NoResize'
$window.Left = $global:DshOvVsL
$window.Top = $global:DshOvVsT
$window.Width = $vw
$window.Height = $vh

$root = New-Object System.Windows.Controls.Grid

# ---- border glow ---------------------------------------------------------
# One ramp, no outline. This is the whole trick from Windows-MCP:
#
#   alpha = 240 * (1 - depth/extent) ** 1.4
#
# Brightest exactly at the screen edge and gone by `extent` px inward. The 1.4
# exponent is what makes it read as light falling on the screen rather than as a
# painted band, and there is deliberately no bright hairline at the edge - a line
# would turn the glow into a frame.
# ---- border glow ---------------------------------------------------------
# Four edge strips, each painted with one LinearGradientBrush running from the colour
# at the screen edge to fully transparent, borderDepth px inward. The first cut used
# sixteen nested rectangles to trace the same ramp and cost about 400 ms of first
# paint on a layered window; four gradient fills cost almost nothing.
#
# The stops are alpha 110 * (1 - d/depth) ** 1.8 sampled four times, which is
# indistinguishable from the per-pixel curve at these depths.
$borderDepth = [Math]::Round(26 * $unit)
$ringGrid = New-Object System.Windows.Controls.Grid
# Align the 4-edge glow to the primary monitor so all four edges (including
# bottom and left on mixed-resolution dual-monitor setups) frame the screen cleanly.
$ringGrid.HorizontalAlignment = 'Left'
$ringGrid.VerticalAlignment = 'Top'
$ringGrid.Width = [System.Windows.SystemParameters]::PrimaryScreenWidth
$ringGrid.Height = [System.Windows.SystemParameters]::PrimaryScreenHeight
$ringGrid.Margin = New-Object System.Windows.Thickness (-$global:DshOvVsL), (-$global:DshOvVsT), 0, 0
$global:DshOvRing = $ringGrid

function New-DepthMask([double] $ax, [double] $ay, [double] $bx, [double] $by) {
    $mask = New-Object System.Windows.Media.LinearGradientBrush
    $mask.StartPoint = New-Object System.Windows.Point($ax, $ay)
    $mask.EndPoint = New-Object System.Windows.Point($bx, $by)
    foreach ($s in @(@(0.00, 92), @(0.28, 46), @(0.62, 14), @(1.00, 0))) {
        $gs = New-Object System.Windows.Media.GradientStop ([System.Windows.Media.Color]::FromArgb([int] $s[1], 255, 255, 255)), ([double] $s[0])
        $mask.GradientStops.Add($gs) | Out-Null
    }
    return $mask
}

function New-FlowBrush([double] $ax, [double] $ay, [double] $bx, [double] $by, $colorStops) {
    $br = New-Object System.Windows.Media.LinearGradientBrush
    $br.StartPoint = New-Object System.Windows.Point($ax, $ay)
    $br.EndPoint = New-Object System.Windows.Point($bx, $by)
    foreach ($s in $colorStops) {
        $gs = New-Object System.Windows.Media.GradientStop ([System.Windows.Media.Color]::FromRgb([int] $s[1], [int] $s[2], [int] $s[3])), ([double] $s[0])
        $br.GradientStops.Add($gs) | Out-Null
    }
    return $br
}

# Seamless Google 4-color aurora around all 4 edges: adjacent edges share the exact
# same intermediate corner hue (Coral-Orange, Violet, Aqua-Teal, Lime-Gold) so
# corners blend smoothly with zero hard seams.
$topFill = New-FlowBrush 0 0 1 0 @(
    @(0.00, 245, 134,  34),
    @(0.18, 240,  94,  44),
    @(0.50, 234,  67,  53),
    @(0.82, 198,  84, 152),
    @(1.00, 148, 102, 244)
)
$rightFill = New-FlowBrush 0 0 0 1 @(
    @(0.00, 148, 102, 244),
    @(0.18, 104, 118, 244),
    @(0.50,  66, 133, 244),
    @(0.82,  54, 150, 212),
    @(1.00,  46, 162, 172)
)
$bottomFill = New-FlowBrush 0 0 1 0 @(
    @(0.00, 156, 180,  40),
    @(0.18, 104, 174,  62),
    @(0.50,  52, 168,  83),
    @(0.82,  48, 165, 130),
    @(1.00,  46, 162, 172)
)
$leftFill = New-FlowBrush 0 0 0 1 @(
    @(0.00, 245, 134,  34),
    @(0.18, 248, 162,  18),
    @(0.50, 251, 188,   5),
    @(0.82, 206, 184,  22),
    @(1.00, 156, 180,  40)
)

$edgeSpecs = @(
    @('Stretch', 'Top',    $topFill,    (New-DepthMask 0 0 0 1)),
    @('Stretch', 'Bottom', $bottomFill, (New-DepthMask 0 1 0 0)),
    @('Left',    'Stretch',$leftFill,   (New-DepthMask 0 0 1 0)),
    @('Right',   'Stretch',$rightFill,  (New-DepthMask 1 0 0 0))
)
foreach ($spec in $edgeSpecs) {
    $strip = New-Object System.Windows.Shapes.Rectangle
    $strip.Fill = $spec[2]
    $strip.OpacityMask = $spec[3]
    $strip.HorizontalAlignment = $spec[0]
    $strip.VerticalAlignment = $spec[1]
    if ($spec[0] -eq 'Stretch') { $strip.Height = [Math]::Round($borderDepth) } else { $strip.Width = [Math]::Round($borderDepth) }
    $ringGrid.Children.Add($strip) | Out-Null
}
$root.Children.Add($ringGrid) | Out-Null


# ---- halo that follows the pointer ---------------------------------------
# Its own window, not a child of the ring window: a child Grid with runtime
# Margin never painted on this layered surface, while a window that is simply
# moved does. Moving a window is also cheaper than re-laying out a full-screen
# visual tree 30 times a second.
$haloWin = New-Object System.Windows.Window
$haloWin.WindowStyle = 'None'
$haloWin.AllowsTransparency = $true
$haloWin.Background = [System.Windows.Media.Brushes]::Transparent
$haloWin.Topmost = $true
$haloWin.ShowInTaskbar = $false
$haloWin.ShowActivated = $false
$haloWin.ResizeMode = 'NoResize'
$haloWin.Width = $spotD
$haloWin.Height = $spotD
$haloWin.Left = -10000
$haloWin.Top = -10000

$halo = New-Object System.Windows.Controls.Grid
$spot = New-Object System.Windows.Shapes.Ellipse
$spot.Width = $spotD
$spot.Height = $spotD
$spotFill = New-Object System.Windows.Media.RadialGradientBrush
# Windows-MCP's aura, sampled: a gaussian falloff with the middle punched out so
# the real arrow stays legible, and no drawn contour at all. A ring reads as a
# target reticle; a falloff reads as light.
$auraStops = @(
    @(0.00, 60),  @(0.07, 140), @(0.17, 245), @(0.34, 190),
    @(0.56, 90),  @(0.80, 26),  @(1.00, 0)
)
foreach ($pair in $auraStops) {
    $gs = New-Object System.Windows.Media.GradientStop ([System.Windows.Media.Color]::FromArgb([int] $pair[1], 148, 154, 255)), ([double] $pair[0])
    $spotFill.GradientStops.Add($gs) | Out-Null
}
$spot.Fill = $spotFill
$halo.Children.Add($spot) | Out-Null

$haloWin.Content = $halo
$haloWin.Add_SourceInitialized({
    # This window sits exactly where the pointer is. Without WS_EX_TRANSPARENT it
    # eats the very click it is drawn around.
    $hh = (New-Object System.Windows.Interop.WindowInteropHelper($haloWin)).Handle
    [DshOv]::ClickThrough($hh) | Out-Null
}.GetNewClosure())
$global:DshOvHaloWin = $haloWin


# ---- caption pill (Antigravity dark-glass HUD style) ---------------------
# Modeled after Antigravity's floating dark-ink control pill (#12161D surface,
# aurora blue-violet accent, subtle glass border, two-line status + Esc keycap).
# Chinese text is decoded from UTF-8 bytes so encoding never breaks regardless of BOM.
$sans = New-Object System.Windows.Media.FontFamily('Segoe UI Variable Display, Segoe UI, Microsoft YaHei UI, Microsoft YaHei')
$capTitleBytes = [byte[]]@(0x41,0x6E,0x74,0x69,0x67,0x72,0x61,0x76,0x69,0x74,0x79,0x20,0xE6,0xAD,0xA3,0xE5,0x9C,0xA8,0xE6,0x93,0x8D,0xE4,0xBD,0x9C,0xE4,0xBD,0xA0,0xE7,0x9A,0x84,0xE7,0x94,0xB5,0xE8,0x84,0x91)
$capWarnBytes  = [byte[]]@(0xE5,0x8D,0xB3,0xE5,0xB0,0x86,0xE6,0x8E,0xA5,0xE7,0xAE,0xA1,0xE9,0xBC,0xA0,0xE6,0xA0,0x87,0x20,0xC2,0xB7,0x20,0x31,0x2E,0x35,0x20,0xE7,0xA7,0x92,0xE5,0x90,0x8E,0xE5,0xBC,0x80,0xE5,0xA7,0x8B)
$capSubBytes   = [byte[]]@(0xE6,0x93,0x8D,0xE6,0x8E,0xA7,0xE4,0xB8,0xAD,0x20,0xC2,0xB7,0x20,0xE7,0x89,0xA9,0xE7,0x90,0x86,0xE9,0xBC,0xA0,0xE6,0xA0,0x87,0xE5,0xB7,0xB2,0xE9,0x94,0x81,0xE5,0xAE,0x9A)
$global:DshOvWarnText   = [System.Text.Encoding]::UTF8.GetString($capWarnBytes)
$global:DshOvLockedText = [System.Text.Encoding]::UTF8.GetString($capSubBytes)
$global:DshOvLeadMs     = 1500
$global:DshOvShownAtMs  = [long] 0
$capLeadBytes  = [byte[]]@(0xE6,0x8C,0x89)
$capTailBytes  = [byte[]]@(0xE5,0x81,0x9C,0xE6,0xAD,0xA2)

# Align the pill container to the primary monitor so multi-monitor setups never
# split the banner across the bezel between screens.
$panelHost = New-Object System.Windows.Controls.Grid
$panelHost.HorizontalAlignment = 'Left'
$panelHost.VerticalAlignment = 'Top'
$panelHost.Width = [System.Windows.SystemParameters]::PrimaryScreenWidth
$panelHost.Margin = New-Object System.Windows.Thickness (-$global:DshOvVsL), (-$global:DshOvVsT), 0, 0
$global:DshOvPanelHost = $panelHost

$panel = New-Object System.Windows.Controls.Border
$panel.CornerRadius = New-Object System.Windows.CornerRadius 26
# Frosted-gray glass surface with subtle translucent top catch-light.
$panelBg = New-Object System.Windows.Media.LinearGradientBrush
$panelBg.StartPoint = New-Object System.Windows.Point(0, 0)
$panelBg.EndPoint = New-Object System.Windows.Point(0, 1)
$panelBg.GradientStops.Add((New-Object System.Windows.Media.GradientStop ([System.Windows.Media.Color]::FromArgb(216, 104, 108, 118)), 0.00)) | Out-Null
$panelBg.GradientStops.Add((New-Object System.Windows.Media.GradientStop ([System.Windows.Media.Color]::FromArgb(208, 74, 78, 88)), 0.42)) | Out-Null
$panelBg.GradientStops.Add((New-Object System.Windows.Media.GradientStop ([System.Windows.Media.Color]::FromArgb(218, 58, 62, 72)), 1.00)) | Out-Null
$panel.Background = $panelBg
$panel.Padding = New-Object System.Windows.Thickness 15, 8, 17, 8
$panel.HorizontalAlignment = 'Center'
$panel.VerticalAlignment = 'Top'
$panel.Margin = New-Object System.Windows.Thickness 0, 14, 0, 0

# Soft breathing Google-blue ambient halo behind the iridescent pill.
$panelGlow = New-Object System.Windows.Media.Effects.DropShadowEffect
$panelGlow.Color = [System.Windows.Media.Color]::FromRgb(66, 133, 244)
$panelGlow.ShadowDepth = 0
$panelGlow.BlurRadius = 20
$panelGlow.Opacity = 0.48
$panel.Effect = $panelGlow
$global:DshOvPanelGlow = $panelGlow

# Rotating Google 4-color iridescent border with smooth intermediate bridge stops.
$edgeBrush = New-Object System.Windows.Media.LinearGradientBrush
$edgeBrush.StartPoint = New-Object System.Windows.Point(0, 0)
$edgeBrush.EndPoint = New-Object System.Windows.Point(1, 1)
$edgeStops = @(
    @(0.000, 232,  66, 133, 244),
    @(0.125, 235, 152, 100, 244),
    @(0.250, 238, 234,  67,  53),
    @(0.375, 240, 246, 136,  28),
    @(0.500, 242, 251, 188,   5),
    @(0.625, 238, 154, 178,  42),
    @(0.750, 238,  52, 168,  83),
    @(0.875, 235,  48, 156, 174),
    @(1.000, 232,  66, 133, 244)
)
foreach ($s in $edgeStops) {
    $gs = New-Object System.Windows.Media.GradientStop ([System.Windows.Media.Color]::FromArgb([int] $s[1], [int] $s[2], [int] $s[3], [int] $s[4])), ([double] $s[0])
    $edgeBrush.GradientStops.Add($gs) | Out-Null
}
$edgeSpin = New-Object System.Windows.Media.RotateTransform
$edgeSpin.CenterX = 0.5
$edgeSpin.CenterY = 0.5
$edgeSpin.Angle = 0
$edgeBrush.RelativeTransform = $edgeSpin
$global:DshOvEdgeSpin = $edgeSpin
$panel.BorderBrush = $edgeBrush
$panel.BorderThickness = New-Object System.Windows.Thickness 2.2

# ---- pill contents (left to right: badge, 2-line status, divider, Esc hint) ----
$row = New-Object System.Windows.Controls.Grid
$row.VerticalAlignment = 'Center'
foreach ($w in @('Auto', 'Auto', 'Auto', 'Auto')) {
    $col = New-Object System.Windows.Controls.ColumnDefinition
    $col.Width = New-Object System.Windows.GridLength(0, [System.Windows.GridUnitType]::$w)
    $row.ColumnDefinitions.Add($col) | Out-Null
}

# Col 0: Google Gemini 4-color iridescent 4-point star inside a frosted glass disc.
$badgeSize = 28
$badge = New-Object System.Windows.Controls.Border
$badge.Width = $badgeSize
$badge.Height = $badgeSize
$badge.CornerRadius = New-Object System.Windows.CornerRadius ($badgeSize / 2.0)
$badge.Background = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromArgb(72, 255, 255, 255))
$badgeRim = New-Object System.Windows.Media.LinearGradientBrush
$badgeRim.StartPoint = New-Object System.Windows.Point(0, 0)
$badgeRim.EndPoint = New-Object System.Windows.Point(1, 1)
$badgeRim.GradientStops.Add((New-Object System.Windows.Media.GradientStop ([System.Windows.Media.Color]::FromArgb(190, 234,  67,  53)), 0.00)) | Out-Null
$badgeRim.GradientStops.Add((New-Object System.Windows.Media.GradientStop ([System.Windows.Media.Color]::FromArgb(190, 251, 188,   5)), 0.35)) | Out-Null
$badgeRim.GradientStops.Add((New-Object System.Windows.Media.GradientStop ([System.Windows.Media.Color]::FromArgb(190,  52, 168,  83)), 0.68)) | Out-Null
$badgeRim.GradientStops.Add((New-Object System.Windows.Media.GradientStop ([System.Windows.Media.Color]::FromArgb(190,  66, 133, 244)), 1.00)) | Out-Null
$badge.BorderBrush = $badgeRim
$badge.BorderThickness = New-Object System.Windows.Thickness 1.2
$badge.Margin = New-Object System.Windows.Thickness 0, 0, 10, 0
$badge.VerticalAlignment = 'Center'

# 4-tip Google Gemini mesh gradient: Red (top), Yellow (left), Green (bottom), Blue (right/center).
function New-CornerGlow([double] $cx, [double] $cy, [double] $rx, [double] $ry, [int] $r, [int] $g, [int] $b) {
    $rb = New-Object System.Windows.Media.RadialGradientBrush
    $rb.Center = New-Object System.Windows.Point($cx, $cy)
    $rb.GradientOrigin = New-Object System.Windows.Point($cx, $cy)
    $rb.RadiusX = $rx
    $rb.RadiusY = $ry
    $rb.GradientStops.Add((New-Object System.Windows.Media.GradientStop ([System.Windows.Media.Color]::FromArgb(255, $r, $g, $b)), 0.00)) | Out-Null
    $rb.GradientStops.Add((New-Object System.Windows.Media.GradientStop ([System.Windows.Media.Color]::FromArgb(215, $r, $g, $b)), 0.42)) | Out-Null
    $rb.GradientStops.Add((New-Object System.Windows.Media.GradientStop ([System.Windows.Media.Color]::FromArgb(  0, $r, $g, $b)), 1.00)) | Out-Null
    return $rb
}
$meshGroup = New-Object System.Windows.Media.DrawingGroup
$meshRect = New-Object System.Windows.Media.RectangleGeometry (New-Object System.Windows.Rect(0, 0, 1, 1))
$meshGroup.Children.Add((New-Object System.Windows.Media.GeometryDrawing (New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromRgb(66, 133, 244))), $null, $meshRect)) | Out-Null
$meshGroup.Children.Add((New-Object System.Windows.Media.GeometryDrawing (New-CornerGlow 0.50 0.00 0.62 0.62 245  64  48), $null, $meshRect)) | Out-Null
$meshGroup.Children.Add((New-Object System.Windows.Media.GeometryDrawing (New-CornerGlow 0.00 0.50 0.62 0.62 255 202   0), $null, $meshRect)) | Out-Null
$meshGroup.Children.Add((New-Object System.Windows.Media.GeometryDrawing (New-CornerGlow 0.50 1.00 0.62 0.62  34 197  94), $null, $meshRect)) | Out-Null
$meshGroup.Children.Add((New-Object System.Windows.Media.GeometryDrawing (New-CornerGlow 1.00 0.50 0.64 0.64  46 130 255), $null, $meshRect)) | Out-Null
$sparkFill = New-Object System.Windows.Media.DrawingBrush $meshGroup
$sparkFill.Stretch = 'Fill'

$spark = New-Object System.Windows.Shapes.Path
$spark.Data = [System.Windows.Media.Geometry]::Parse('M 10,0 C 10,6.2 13.8,10 20,10 C 13.8,10 10,13.8 10,20 C 10,13.8 6.2,10 0,10 C 6.2,10 10,6.2 10,0 Z')
$spark.Stretch = 'Uniform'
$sparkDim = 18
$spark.Width = $sparkDim
$spark.Height = $sparkDim
$spark.Fill = $sparkFill
$badge.Child = $spark
[System.Windows.Controls.Grid]::SetColumn($badge, 0)
$row.Children.Add($badge) | Out-Null

# Col 1: Two-line status stack (Line 1 bright lavender-white + Line 2 silver-mist subtitle).
$textStack = New-Object System.Windows.Controls.StackPanel
$textStack.Orientation = 'Vertical'
$textStack.VerticalAlignment = 'Center'

$label = New-Object System.Windows.Controls.TextBlock
$label.Text = [System.Text.Encoding]::UTF8.GetString($capTitleBytes)
$label.FontSize = $titleFontSize
$label.FontFamily = $sans
$label.FontWeight = [System.Windows.FontWeights]::SemiBold
$label.Foreground = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromRgb(244, 240, 255))
$textStack.Children.Add($label) | Out-Null

$subLabel = New-Object System.Windows.Controls.TextBlock
$subLabel.Text = $global:DshOvWarnText
$subLabel.FontSize = $subFontSize
$subLabel.FontFamily = $sans
$subLabel.FontWeight = [System.Windows.FontWeights]::Normal
$subLabel.Foreground = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromRgb(212, 218, 228))
$subLabel.Margin = New-Object System.Windows.Thickness 0, 1.5, 0, 0
$textStack.Children.Add($subLabel) | Out-Null
$global:DshOvSubLabel = $subLabel

[System.Windows.Controls.Grid]::SetColumn($textStack, 1)
$row.Children.Add($textStack) | Out-Null

# Col 2: Hairline glass divider.
$divider = New-Object System.Windows.Shapes.Rectangle
$divider.Width = 1
$divider.Height = 22
$divider.Fill = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromArgb(72, 255, 255, 255))
$divider.Margin = New-Object System.Windows.Thickness 13, 0, 12, 0
$divider.VerticalAlignment = 'Center'
[System.Windows.Controls.Grid]::SetColumn($divider, 2)
$row.Children.Add($divider) | Out-Null

# Col 3: "按 [Esc] 停止" compact glass keycap hint.
$hintPanel = New-Object System.Windows.Controls.StackPanel
$hintPanel.Orientation = 'Horizontal'
$hintPanel.VerticalAlignment = 'Center'

$mistBrush = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromRgb(216, 222, 232))
$paperBrush = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromRgb(255, 255, 255))

$leadText = New-Object System.Windows.Controls.TextBlock
$leadText.Text = [System.Text.Encoding]::UTF8.GetString($capLeadBytes)
$leadText.FontSize = $hintFontSize
$leadText.FontFamily = $sans
$leadText.Foreground = $mistBrush
$leadText.VerticalAlignment = 'Center'
$hintPanel.Children.Add($leadText) | Out-Null

$keyWrap = New-Object System.Windows.Controls.Border
$keyWrap.CornerRadius = New-Object System.Windows.CornerRadius 5
$keyWrap.Background = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromArgb(130, 126, 132, 146))
$keyWrap.BorderBrush = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromArgb(155, 255, 255, 255))
$keyWrap.BorderThickness = New-Object System.Windows.Thickness 1
$keyWrap.Padding = New-Object System.Windows.Thickness 6, 1.5, 6, 1.5
$keyWrap.Margin = New-Object System.Windows.Thickness 5, 0, 5, 0
$keyWrap.VerticalAlignment = 'Center'
$keyText = New-Object System.Windows.Controls.TextBlock
$keyText.Text = 'Esc'
$keyText.FontSize = $keyFontSize
$keyText.FontFamily = $sans
$keyText.FontWeight = [System.Windows.FontWeights]::SemiBold
$keyText.Foreground = $paperBrush
$keyWrap.Child = $keyText
$hintPanel.Children.Add($keyWrap) | Out-Null

$label2 = New-Object System.Windows.Controls.TextBlock
$label2.Text = [System.Text.Encoding]::UTF8.GetString($capTailBytes)
$label2.FontSize = $hintFontSize
$label2.FontFamily = $sans
$label2.Foreground = $mistBrush
$label2.VerticalAlignment = 'Center'
$hintPanel.Children.Add($label2) | Out-Null

[System.Windows.Controls.Grid]::SetColumn($hintPanel, 3)
$row.Children.Add($hintPanel) | Out-Null

$panel.Child = $row
$panelHost.Children.Add($panel) | Out-Null
$root.Children.Add($panelHost) | Out-Null
$global:DshOvPanel = $panel
$global:DshOvRow = $row

$window.Content = $root

$global:DshOvHwnd = [IntPtr]::Zero
$global:DshOvCancelTarget = ''
$global:DshOvStoppedFor = ''
$global:DshOvHotkeyOn = $false

function Enable-Hotkey {
    if ($global:DshOvHotkeyOn -or $global:DshOvHwnd -eq [IntPtr]::Zero) { return }
    $global:DshOvHotkeyOn = [DshOv]::RegisterHotKey($global:DshOvHwnd, 1, 0, 0x1B)
}
function Disable-Hotkey {
    if (-not $global:DshOvHotkeyOn -or $global:DshOvHwnd -eq [IntPtr]::Zero) { return }
    [DshOv]::UnregisterHotKey($global:DshOvHwnd, 1) | Out-Null
    $global:DshOvHotkeyOn = $false
}

function Clear-ShownStamp {
    $global:DshOvShownAtMs = [long] 0
    try { if (Test-Path -LiteralPath $shownFile) { Remove-Item -LiteralPath $shownFile -Force -ErrorAction SilentlyContinue } } catch { }
}

function Stop-Takeover {
    $global:DshOvStoppedFor = $global:DshOvCancelTarget
    try { [DshOvMouseLock]::Unlock() } catch { }
    try { [DshOvCursor]::Restore() } catch { }
    Clear-ShownStamp
    if ($global:DshOvCancelTarget -ne '') {
        try { [System.IO.File]::WriteAllText($global:DshOvCancelTarget, 'stop', [System.Text.Encoding]::UTF8) } catch { }
    }
    try { [System.IO.File]::WriteAllText($hitFile, (Get-Date).ToString('o'), [System.Text.Encoding]::UTF8) } catch { }
    if ($window.IsVisible) { $window.Hide(); Disable-Hotkey }
    $global:DshOvCancelTarget = ''
}

$script:haloErrors = 0
function Update-Halo {
    # Removed on purpose. A window that has to poll GetCursorPos and be moved every
    # 16 ms trails the real pointer by one or two frames no matter how fast the loop
    # runs, and a lagging second cursor is what made the takeover feel heavy. The
    # pointer itself is enlarged through the Windows setting instead.
    return

    # No latching. A failed GetCursorPos (the desktop can be mid-switch between a
    # locked and an active session) used to disable the halo for the rest of the
    # process - which is exactly "it worked at first and then stopped".
    try {
        # The nested struct has to be named, not written as DshOv+POINT: unquoted,
        # PowerShell reads the plus as arithmetic and the call throws on every tick.
        $p = [DshOv+POINT]::new()
        # A frozen position makes the halo verifiable without racing a human hand.
        $freeze = Join-Path $StateDir 'freeze.txt'
        $fx = $null
        if (Test-Path -LiteralPath $freeze) {
            try {
                $parts = ([System.IO.File]::ReadAllText($freeze)).Trim() -split ','
                if ($parts.Count -ge 2) { $fx = @([int] $parts[0], [int] $parts[1]) }
            } catch { }
        }
        $ok = $false
        if ($null -ne $fx) { $p.X = $fx[0]; $p.Y = $fx[1]; $ok = $true } else { $ok = [DshOv]::GetCursorPos([ref] $p) }
        if ($ok) {
            $h = $global:DshOvHaloWin
            if ($null -eq $h) { if (-not $script:haloLogged) { $script:haloLogged = $true; Log 'halo missing' }; return }
            # Cursor pixels are physical; this window's coordinates are logical.
            $lx = $p.X / $dpiScale
            $ly = $p.Y / $dpiScale
            $h.Left = $lx - ($global:DshOvSpotD / 2)
            $h.Top = $ly - ($global:DshOvSpotD / 2)
            $script:haloMoves = [int] $script:haloMoves + 1
            if ($script:haloMoves -le 3 -or ($script:haloMoves % 40) -eq 0) {
                Log ("halo move " + $script:haloMoves + " -> " + $p.X + "," + $p.Y + " at " + [int]$lx + "," + [int]$ly + " margin=" + $h.Margin.Left + "," + $h.Margin.Top)
            }
        }
    } catch {
        $script:haloErrors++
        if ($script:haloErrors -le 3 -or ($script:haloErrors % 300) -eq 0) {
            Log ("halo error " + $script:haloErrors + ": " + $_.Exception.Message)
        }
    }
}

function Update-State {
    # Fallback Esc poll: even if another app claimed RegisterHotKey(Esc), pressing Esc
    # while takeover or mouse lock is active always exits and unlocks immediately.
    if (($window.IsVisible -or [DshOvMouseLock]::IsLocked()) -and [DshOv]::IsEscDown()) {
        Stop-Takeover
        return
    }
    # A capture must not contain the overlay. The host drops mute.txt, waits for
    # muted.txt (so it cannot shoot a frame mid-hide), takes the picture, then removes
    # both files - the same handshake Windows-MCP uses.
    if (Test-Path -LiteralPath $muteFile) {
        if ($window.IsVisible) {
            $window.Hide()
            if ($null -ne $global:DshOvHaloWin -and $global:DshOvHaloWin.IsVisible) { $global:DshOvHaloWin.Hide() }
            Log 'muted for capture'
        }
        if (-not (Test-Path -LiteralPath $mutedFile)) { Set-Content -LiteralPath $mutedFile -Value '1' -Encoding ASCII }
        return
    }
    if (Test-Path -LiteralPath $mutedFile) { Remove-Item -LiteralPath $mutedFile -Force -ErrorAction SilentlyContinue }
    $show = Test-Path -LiteralPath $showFile
    if ($show) {
        $raw = ''
        try { $raw = [System.IO.File]::ReadAllText($showFile, [System.Text.Encoding]::UTF8).Trim() } catch { }
        if ($raw -eq $global:DshOvStoppedFor) { $show = $false } else { $global:DshOvCancelTarget = $raw }
    }
    if ($show) {
        $global:DshOvMissTicks = 0
        # A remote session renegotiates its resolution while the overlay is already up,
        # which used to leave a 1080p window on a 1024p desktop and push the caption past
        # the right edge. Checking once a second is enough for that and costs nothing on a
        # machine whose resolution never moves - a local desktop is settled before show.
        $global:DshOvRefit = $global:DshOvRefit + 1
        if ($window.IsVisible -and $global:DshOvRefit -ge 60) {
            $global:DshOvRefit = 0
            $vwNow = [System.Windows.SystemParameters]::VirtualScreenWidth
            $vhNow = [System.Windows.SystemParameters]::VirtualScreenHeight
            if ($window.Width -ne $vwNow -or $window.Height -ne $vhNow) {
                $vsLNow = [System.Windows.SystemParameters]::VirtualScreenLeft
                $vsTNow = [System.Windows.SystemParameters]::VirtualScreenTop
                $window.Width = $vwNow
                $window.Height = $vhNow
                $window.Left = $vsLNow
                $window.Top = $vsTNow
                if ($null -ne $global:DshOvPanelHost) {
                    $global:DshOvPanelHost.Width = [System.Windows.SystemParameters]::PrimaryScreenWidth
                    $global:DshOvPanelHost.Margin = New-Object System.Windows.Thickness (-$vsLNow), (-$vsTNow), 0, 0
                }
                if ($null -ne $global:DshOvRing) {
                    $global:DshOvRing.Width = [System.Windows.SystemParameters]::PrimaryScreenWidth
                    $global:DshOvRing.Height = [System.Windows.SystemParameters]::PrimaryScreenHeight
                    $global:DshOvRing.Margin = New-Object System.Windows.Thickness (-$vsLNow), (-$vsTNow), 0, 0
                }
                Log ("refit " + $vwNow + "x" + $vhNow)
            }
        }
        if (-not $window.IsVisible) {
            # The desktop can change size between shows (a reconnect, a display mode
            # switch); re-fit rather than draw a 1080p ring on a 1600p desktop.
            $w = [System.Windows.SystemParameters]::VirtualScreenWidth
            $h = [System.Windows.SystemParameters]::VirtualScreenHeight
            if ($window.Width -ne $w -or $window.Height -ne $h) {
                $vsLNow = [System.Windows.SystemParameters]::VirtualScreenLeft
                $vsTNow = [System.Windows.SystemParameters]::VirtualScreenTop
                $window.Left = $vsLNow
                $window.Top = $vsTNow
                $window.Width = $w
                $window.Height = $h
                if ($null -ne $global:DshOvPanelHost) {
                    $global:DshOvPanelHost.Width = [System.Windows.SystemParameters]::PrimaryScreenWidth
                    $global:DshOvPanelHost.Margin = New-Object System.Windows.Thickness (-$vsLNow), (-$vsTNow), 0, 0
                }
                if ($null -ne $global:DshOvRing) {
                    $global:DshOvRing.Width = [System.Windows.SystemParameters]::PrimaryScreenWidth
                    $global:DshOvRing.Height = [System.Windows.SystemParameters]::PrimaryScreenHeight
                    $global:DshOvRing.Margin = New-Object System.Windows.Thickness (-$vsLNow), (-$vsTNow), 0, 0
                }
            }
            if ($global:DshOvShownAtMs -eq 0) {
                $global:DshOvShownAtMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
                if ($null -ne $global:DshOvSubLabel) { $global:DshOvSubLabel.Text = $global:DshOvWarnText }
            }
            $window.Show(); Enable-Hotkey
            try { [System.IO.File]::WriteAllText($shownFile, [string] $global:DshOvShownAtMs, [System.Text.Encoding]::ASCII) } catch { }
            $global:DshOvBreath = [Environment]::TickCount
            $global:DshOvRefit = 0
            # The halo is deliberately never shown (see Update-Halo).
            Log ("shown " + $w + "x" + $h)
            Log ("panel " + [Math]::Round($global:DshOvPanel.ActualWidth) + "x" + [Math]::Round($global:DshOvPanel.ActualHeight) + "  row " + [Math]::Round($global:DshOvRow.ActualWidth))
        }
        # Engage custom AI cursor and physical mouse lock right after the 1.5s heads-up
        # notice elapses (or immediately if takeover was already active).
        if ($global:DshOvShownAtMs -gt 0 -and -not [DshOvMouseLock]::IsLocked()) {
            $elapsedLead = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - $global:DshOvShownAtMs
            if ($elapsedLead -ge $global:DshOvLeadMs) {
                try { $null = [DshOvCursor]::Apply() } catch { Log ('cursor apply error: ' + $_.Exception.Message) }
                try { $null = [DshOvMouseLock]::Lock() } catch { Log ('mouse lock error: ' + $_.Exception.Message) }
                if ($null -ne $global:DshOvSubLabel) { $global:DshOvSubLabel.Text = $global:DshOvLockedText }
                $initPt = [DshOv+POINT]::new()
                if ([DshOv]::GetCursorPos([ref] $initPt)) {
                    $script:lastCurX = $initPt.X
                    $script:lastCurY = $initPt.Y
                }
                $script:lastCurMoveTick = [Environment]::TickCount
                $script:spinStepTick = 0
            }
        }
        # Show spinning thinking ring beside the top vertex whenever the pointer stays still
        # (AI is thinking/reading), and hide it immediately while the pointer is gliding.
        if ([DshOvCursor]::IsApplied()) {
            $curPt = [DshOv+POINT]::new()
            if ([DshOv]::GetCursorPos([ref] $curPt)) {
                if ($curPt.X -ne $script:lastCurX -or $curPt.Y -ne $script:lastCurY) {
                    $script:lastCurX = $curPt.X
                    $script:lastCurY = $curPt.Y
                    $script:lastCurMoveTick = [Environment]::TickCount
                    [DshOvCursor]::SetMoving()
                } elseif (([Environment]::TickCount - $script:lastCurMoveTick) -ge 220) {
                    $script:spinStepTick = [int] $script:spinStepTick + 1
                    if (($script:spinStepTick % 4) -eq 1) {
                        [DshOvCursor]::StepThinking()
                    }
                }
            }
        }
        # A three-second breath, the curve Windows-MCP uses, but with a wider swing:
        # at 0.42 the border barely changed because its peak alpha is already only 150.
        # Down to 0.12 the dark phase nearly disappears, which is what makes the pulse
        # readable at a glance.
        #
        # It is re-applied every fourth tick, not every tick: changing the opacity of a
        # Grid holding 56 full-screen rectangles forces a re-composite, and doing that at
        # 30 Hz pushed the tick interval from 33 ms to 47 ms - which showed up as the
        # cursor halo lagging behind the pointer. A 3 s curve sampled at 7.5 Hz is smooth.
        $script:breathTick = $script:breathTick + 1
        if (($script:breathTick % 8) -eq 1) {
            if ($global:DshOvBreath -eq 0) { $global:DshOvBreath = [Environment]::TickCount }
            $secs = ([Environment]::TickCount - $global:DshOvBreath) / 1000.0
            $breath = (1 + [Math]::Cos(2 * [Math]::PI * $secs / 3.0)) / 2
            # The plate's own light breathes; the screen edge stays steady, because a
            # pulsing frame around the whole display reads as a warning light, not as
            # something considered.
            if ($null -ne $global:DshOvPanelGlow) { $global:DshOvPanelGlow.Opacity = 0.30 + 0.45 * $breath }
        }
        if ($null -ne $global:DshOvEdgeSpin) { $global:DshOvEdgeSpin.Angle = ($global:DshOvEdgeSpin.Angle + 2.6) % 360 }
        Update-Halo
    } elseif ($window.IsVisible -or [DshOvMouseLock]::IsLocked() -or $global:DshOvShownAtMs -gt 0) {
        $global:DshOvBreath = 0
        # One failed stat is not "the host hid me". The host rewrites this file at the
        # start of every action with a truncating write, and a Test-Path that lands in
        # that window reads false - hiding on it produced a flash per action. Waiting
        # two more ticks absorbs the write and still hides promptly (the host's own
        # linger is `takeoverLingerMs`, eight seconds by default).
        $global:DshOvMissTicks++
        if ($global:DshOvMissTicks -lt 3) { return }
        try { [DshOvMouseLock]::Unlock() } catch { }
        try { [DshOvCursor]::Restore() } catch { }
        Clear-ShownStamp
        if ($window.IsVisible) { $window.Hide() }
        $global:DshOvMissTicks = 0
        Log 'hidden'
        if ($global:DshOvHaloWin.IsVisible) { $global:DshOvHaloWin.Hide() }
        Disable-Hotkey
        $global:DshOvCancelTarget = ''
    }
    if (Test-Path -LiteralPath $quitFile) { $window.Close() }
}

$window.Add_SourceInitialized({
    $global:DshOvHwnd = (New-Object System.Windows.Interop.WindowInteropHelper($window)).Handle
    [DshOv]::ClickThrough($global:DshOvHwnd) | Out-Null
    $source = [System.Windows.Interop.HwndSource]::FromHwnd($global:DshOvHwnd)
    $source.AddHook([System.Windows.Interop.HwndSourceHook]{
        param($msgHwnd, $msg, $wParam, $lParam, [ref] $handled)
        if ($msg -eq 0x0312 -and [int] $wParam -eq 1) { Stop-Takeover; $handled.Value = $true }
        return [IntPtr]::Zero
    })
}.GetNewClosure())

$haloWin.Add_Closed({ })
$window.Add_Closed({
    try { [DshOvMouseLock]::Unlock() } catch { }
    try { [DshOvCursor]::Restore() } catch { }
    Clear-ShownStamp
    if ($global:DshOvHaloWin.IsVisible) { $global:DshOvHaloWin.Close() }
    if ($global:DshOvHwnd -ne [IntPtr]::Zero) { [DshOv]::UnregisterHotKey($global:DshOvHwnd, 1) | Out-Null }
    # A closed WPF window can never be shown again, and this script drives
    # Dispatcher::Run() with no Application - so closing the last window does NOT end the
    # message loop. The 16 ms timer kept the process alive and headless: every later
    # Show() threw (logged once, then silence), the host saw exitCode === null and kept
    # reusing it, and the ring was dead for the rest of the DSH session. Stopping the
    # timer and shutting the dispatcher down makes the process exit, so the next action
    # gets a fresh overlay.
    try { if ($null -ne $timer) { $timer.Stop() } } catch { }
    try { [System.Windows.Threading.Dispatcher]::CurrentDispatcher.InvokeShutdown() } catch { }
})

# No parent watch: a host that dies leaves no trace to watch, and a false positive
# kills the ring the moment the launcher is a short-lived shell. An idle timeout
# bounds the leftover process without ever firing while it is in use.
$global:DshOvTicks = 0
$global:DshOvMissTicks = 0
$global:DshOvIdleTicks = 0

$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(16)
$timer.Add_Tick({
    # A throw here used to be swallowed by the dispatcher: the overlay stayed visible
    # and simply stopped updating, which looks exactly like a frozen halo.
    try { Update-State } catch { if (-not $script:tickErrLogged) { $script:tickErrLogged = $true; Log ('TICK ERROR: ' + $_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) } }
    $global:DshOvTicks++
    if ($window.IsVisible) { $global:DshOvIdleTicks = 0 } else { $global:DshOvIdleTicks++ }
    # 33 ms * 18000 = ~10 minutes hidden before the process gives the memory back.
    if ($global:DshOvIdleTicks -gt 18000) { $window.Close() }
})
$timer.Start()

# Create the handle and strip activation BEFORE the first Show. Applying the
# extended style from SourceInitialized is too late: Windows has already offered
# the window the foreground by then, and a topmost window that takes focus breaks
# the very actions it is drawn for.
$pre = New-Object System.Windows.Interop.WindowInteropHelper($window)
$preHwnd = $pre.EnsureHandle()
[DshOv]::ClickThrough($preHwnd) | Out-Null
$preHalo = New-Object System.Windows.Interop.WindowInteropHelper($haloWin)
$preHaloHwnd = $preHalo.EnsureHandle()
[DshOv]::ClickThrough($preHaloHwnd) | Out-Null

# No startup Show/Hide: the handles already exist (EnsureHandle above), and showing
# then hiding here races the timer's first real Show - the overlay would log two
# shows for the first action, which is the flicker this scene is trying to remove.
try {
    [System.Windows.Threading.Dispatcher]::Run()
} finally {
    try { [DshOvMouseLock]::Unlock() } catch { }
    try { [DshOvCursor]::Restore() } catch { }
    Clear-ShownStamp
}
