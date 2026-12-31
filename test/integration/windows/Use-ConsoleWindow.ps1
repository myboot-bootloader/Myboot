<#
Types into, or reads the visible text of, another process's console window, so a
test can use the window the way a person does.
Run it in its own powershell.exe: it leaves its own console to attach to the
target's, so the text read goes to -OutFile instead of the screen.
#>
param(
    [Parameter(Mandatory)][int]$ProcessId,
    [string]$TypeBase64,   # UTF-16 text; `r presses Enter
    [Parameter(Mandatory)][string]$OutFile
)
$ErrorActionPreference = 'Stop'
Add-Type -Namespace MyBootTest -Name ConsoleWindow -MemberDefinition @'
[StructLayout(LayoutKind.Sequential)] public struct Coord { public short X, Y; }
[StructLayout(LayoutKind.Sequential)] public struct Rect { public short Left, Top, Right, Bottom; }
[StructLayout(LayoutKind.Sequential)] public struct BufferInfo { public Coord Size, Cursor; public short Attributes; public Rect Window; public Coord Max; }
[StructLayout(LayoutKind.Explicit, CharSet=CharSet.Unicode)] public struct KeyRecord {
    [FieldOffset(0)] public ushort EventType; [FieldOffset(4)] public int KeyDown; [FieldOffset(8)] public ushort Repeat;
    [FieldOffset(10)] public ushort VirtualKey; [FieldOffset(12)] public ushort ScanCode; [FieldOffset(14)] public char Char; [FieldOffset(16)] public uint ControlKeys; }
[DllImport("kernel32.dll", EntryPoint="WriteConsoleInputW", SetLastError=true)] static extern bool WriteConsoleInput(IntPtr h, KeyRecord[] records, uint length, out uint written);
[DllImport("kernel32.dll")] static extern bool FreeConsole();
[DllImport("kernel32.dll", SetLastError=true)] static extern bool AttachConsole(int pid);
[DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern IntPtr CreateFile(string name, uint access, uint share, IntPtr sec, uint mode, uint flags, IntPtr tmpl);
[DllImport("kernel32.dll", SetLastError=true)] static extern bool GetConsoleScreenBufferInfo(IntPtr h, out BufferInfo info);
[DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern bool ReadConsoleOutputCharacter(IntPtr h, System.Text.StringBuilder text, uint length, Coord at, out uint read);
static void Check(bool ok) { if (!ok) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error()); }
static IntPtr Open(int pid, string name) {
    FreeConsole();
    Check(AttachConsole(pid));
    IntPtr h = CreateFile(name, 0xC0000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
    Check(h != new IntPtr(-1));
    return h;
}
public static void Type(int pid, string text) {
    IntPtr h = Open(pid, "CONIN$");
    foreach (char c in text) {
        var keys = new KeyRecord[2];
        for (int i = 0; i < 2; i++) {
            keys[i].EventType = 1; keys[i].KeyDown = 1 - i; keys[i].Repeat = 1; keys[i].Char = c;
            keys[i].VirtualKey = (ushort)(c == '\r' ? 13 : 0);
        }
        uint written; Check(WriteConsoleInput(h, keys, 2, out written));
    }
}
public static string Read(int pid) {
    IntPtr h = Open(pid, "CONOUT$");
    BufferInfo info; Check(GetConsoleScreenBufferInfo(h, out info));
    var all = new System.Text.StringBuilder();
    for (short y = 0; y <= info.Cursor.Y; y++) {
        var line = new System.Text.StringBuilder(info.Size.X + 1);
        uint read; Coord at; at.X = 0; at.Y = y;
        Check(ReadConsoleOutputCharacter(h, line, (uint)info.Size.X, at, out read));
        all.AppendLine(line.ToString(0, Math.Min((int)read, line.Length)).TrimEnd());
    }
    return all.ToString();
}
'@
try {
    if ($TypeBase64) {
        [MyBootTest.ConsoleWindow]::Type($ProcessId, [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($TypeBase64)))
        $text = 'typed'
    }
    else { $text = [MyBootTest.ConsoleWindow]::Read($ProcessId) }
} catch { $text = "UNREADABLE: $($_.Exception.GetBaseException().Message)" }
[IO.File]::WriteAllText($OutFile, $text)
