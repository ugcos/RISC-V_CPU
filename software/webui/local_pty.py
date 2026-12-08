"""Windows native pseudoconsole transport. No third-party Python dependency."""
import ctypes as C
from ctypes import wintypes as W
import subprocess
import threading


class COORD(C.Structure):
    _fields_ = [("X", C.c_short), ("Y", C.c_short)]


class STARTUPINFO(C.Structure):
    _fields_ = [("cb", W.DWORD), ("lpReserved", W.LPWSTR), ("lpDesktop", W.LPWSTR), ("lpTitle", W.LPWSTR),
                ("dwX", W.DWORD), ("dwY", W.DWORD), ("dwXSize", W.DWORD), ("dwYSize", W.DWORD),
                ("dwXCountChars", W.DWORD), ("dwYCountChars", W.DWORD), ("dwFillAttribute", W.DWORD),
                ("dwFlags", W.DWORD), ("wShowWindow", W.WORD), ("cbReserved2", W.WORD),
                ("lpReserved2", C.POINTER(W.BYTE)), ("hStdInput", W.HANDLE), ("hStdOutput", W.HANDLE), ("hStdError", W.HANDLE)]


class STARTUPINFOEX(C.Structure):
    _fields_ = [("StartupInfo", STARTUPINFO), ("lpAttributeList", C.c_void_p)]


class PROCESS_INFORMATION(C.Structure):
    _fields_ = [("hProcess", W.HANDLE), ("hThread", W.HANDLE), ("dwProcessId", W.DWORD), ("dwThreadId", W.DWORD)]


class ConPtyProcess:
    def __init__(self, argv, cwd, columns=100, rows=28):
        k = self.k = C.WinDLL("kernel32", use_last_error=True)
        defs = {
            "CreatePipe": ([C.POINTER(W.HANDLE), C.POINTER(W.HANDLE), C.c_void_p, W.DWORD], W.BOOL),
            "CreatePseudoConsole": ([COORD, W.HANDLE, W.HANDLE, W.DWORD, C.POINTER(W.HANDLE)], C.c_long),
            "ResizePseudoConsole": ([W.HANDLE, COORD], C.c_long),
            "ClosePseudoConsole": ([W.HANDLE], None),
            "CloseHandle": ([W.HANDLE], W.BOOL),
            "InitializeProcThreadAttributeList": ([C.c_void_p, W.DWORD, W.DWORD, C.POINTER(C.c_size_t)], W.BOOL),
            "UpdateProcThreadAttribute": ([C.c_void_p, W.DWORD, C.c_size_t, C.c_void_p, C.c_size_t, C.c_void_p, C.c_void_p], W.BOOL),
            "DeleteProcThreadAttributeList": ([C.c_void_p], None),
            "CreateProcessW": ([W.LPCWSTR, W.LPWSTR, C.c_void_p, C.c_void_p, W.BOOL, W.DWORD, C.c_void_p, W.LPCWSTR, C.POINTER(STARTUPINFOEX), C.POINTER(PROCESS_INFORMATION)], W.BOOL),
            "ReadFile": ([W.HANDLE, C.c_void_p, W.DWORD, C.POINTER(W.DWORD), C.c_void_p], W.BOOL),
            "WriteFile": ([W.HANDLE, C.c_void_p, W.DWORD, C.POINTER(W.DWORD), C.c_void_p], W.BOOL),
            "GetExitCodeProcess": ([W.HANDLE, C.POINTER(W.DWORD)], W.BOOL),
        }
        for name, (args, result) in defs.items():
            fn = getattr(k, name); fn.argtypes = args; fn.restype = result
        self.input, self.output, self.hpc, self.process = W.HANDLE(), W.HANDLE(), W.HANDLE(), None
        self.write_lock = threading.Lock()
        input_read, output_write = W.HANDLE(), W.HANDLE()
        attrs = None
        try:
            self._check(k.CreatePipe(C.byref(input_read), C.byref(self.input), None, 0))
            self._check(k.CreatePipe(C.byref(self.output), C.byref(output_write), None, 0))
            hr = k.CreatePseudoConsole(COORD(columns, rows), input_read, output_write, 0, C.byref(self.hpc))
            if hr < 0:
                raise OSError(f"CreatePseudoConsole: 0x{hr & 0xffffffff:08x}")
            size = C.c_size_t()
            k.InitializeProcThreadAttributeList(None, 1, 0, C.byref(size))
            attrs = C.create_string_buffer(size.value)
            self._check(k.InitializeProcThreadAttributeList(attrs, 1, 0, C.byref(size)))
            self._check(k.UpdateProcThreadAttribute(attrs, 0, 0x20016, self.hpc, C.sizeof(W.HANDLE), None, None))
            si, pi = STARTUPINFOEX(), PROCESS_INFORMATION()
            si.StartupInfo.cb = C.sizeof(si); si.StartupInfo.dwFlags = 0x101; si.StartupInfo.wShowWindow = 0
            si.lpAttributeList = C.cast(attrs, C.c_void_p)
            command = C.create_unicode_buffer(subprocess.list2cmdline([str(v) for v in argv]))
            self._check(k.CreateProcessW(None, command, None, None, False, 0x80000 | 0x400, None, str(cwd), C.byref(si), C.byref(pi)))
            self.process, self.pid = pi.hProcess, pi.dwProcessId
            k.CloseHandle(pi.hThread)
        except BaseException:
            self.close(); raise
        finally:
            if attrs is not None:
                k.DeleteProcThreadAttributeList(attrs)
            for handle in (input_read, output_write):
                if handle.value:
                    k.CloseHandle(handle)

    @staticmethod
    def _check(ok):
        if not ok:
            raise C.WinError(C.get_last_error())

    def poll(self):
        if self.process is None:
            return 0
        code = W.DWORD()
        if not self.k.GetExitCodeProcess(self.process, C.byref(code)):
            return 0
        return None if code.value == 259 else code.value

    def read(self):
        b, size = C.create_string_buffer(4096), W.DWORD()
        if not self.k.ReadFile(self.output, b, len(b), C.byref(size), None):
            if C.get_last_error() in (6, 109, 232, 995):
                return b""
            raise C.WinError(C.get_last_error())
        return b.raw[:size.value]

    def write(self, data):
        with self.write_lock:
            offset = 0
            while offset < len(data):
                chunk = C.create_string_buffer(data[offset:]); count = W.DWORD()
                self._check(self.k.WriteFile(self.input, chunk, len(data) - offset, C.byref(count), None))
                offset += count.value

    def resize(self, columns, rows):
        hr = self.k.ResizePseudoConsole(self.hpc, COORD(max(20, min(400, columns)), max(5, min(200, rows))))
        if hr < 0:
            raise OSError(f"ResizePseudoConsole: 0x{hr & 0xffffffff:08x}")

    def close(self):
        # Keep the output reader alive while ConPTY emits its final screen update.
        if self.hpc.value:
            self.k.ClosePseudoConsole(self.hpc); self.hpc = W.HANDLE()
        for name in ("input", "output", "process"):
            h = getattr(self, name, None)
            if h and (not isinstance(h, W.HANDLE) or h.value):
                self.k.CloseHandle(h)
            setattr(self, name, W.HANDLE() if name != "process" else None)