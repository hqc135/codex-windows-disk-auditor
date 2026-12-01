using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace DiskAudit {
    public sealed class FileIdentity {
        [StructLayout(LayoutKind.Sequential)]
        private struct Info {
            public uint Attributes;
            public System.Runtime.InteropServices.ComTypes.FILETIME Created, Accessed, Written;
            public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
        }
        [DllImport("kernel32", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern SafeFileHandle CreateFileW(string path, uint access, uint share,
            IntPtr security, uint disposition, uint flags, IntPtr template);
        [DllImport("kernel32", SetLastError = true)]
        private static extern bool GetFileInformationByHandle(SafeFileHandle handle, out Info info);
        public string Key { get; private set; }
        public uint Links { get; private set; }
        private const uint OpenEntry = 0x02200000; // BACKUP_SEMANTICS | OPEN_REPARSE_POINT
        private const uint DeleteAccess = 0x00010000;
        [DllImport("kernel32", SetLastError = true)]
        private static extern bool SetFileInformationByHandle(SafeFileHandle handle, int infoClass,
            ref byte disposition, uint size);

        private static Info Inspect(SafeFileHandle handle, string path) {
            Info info;
            if (handle.IsInvalid || !GetFileInformationByHandle(handle, out info))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            if ((info.Attributes & 0x400) != 0)
                throw new System.IO.IOException("Reparse point encountered: " + path);
            return info;
        }
        private static string IdentityKey(Info info) {
            return String.Format("{0:X8}:{1:X8}{2:X8}", info.Volume, info.IndexHigh, info.IndexLow);
        }
        public static FileIdentity Read(string path) {
            using (var handle = CreateFileW(path, 0, 7, IntPtr.Zero, 3, OpenEntry, IntPtr.Zero)) {
                var info = Inspect(handle, path);
                return new FileIdentity { Key = IdentityKey(info), Links = info.Links };
            }
        }

        public static void DeleteReviewed(string path, string key, bool directory, long length, long writeTime) {
            // Disallow concurrent writes and renames while checking and disposing this entry.
            using (var handle = CreateFileW(path, DeleteAccess | 0x80, 1, IntPtr.Zero, 3, OpenEntry, IntPtr.Zero)) {
                var info = Inspect(handle, path);
                long actualTime = ((long)info.Written.dwHighDateTime << 32) | (uint)info.Written.dwLowDateTime;
                long actualLength = ((long)info.SizeHigh << 32) | info.SizeLow;
                if (IdentityKey(info) != key || directory != ((info.Attributes & 0x10) != 0) ||
                    (!directory && (actualLength != length || actualTime != writeTime)))
                    throw new System.IO.IOException("Reviewed entry changed: " + path);
                byte dispose = 1;
                // FileDispositionInfo is non-recursive. A nonempty directory fails closed.
                if (!SetFileInformationByHandle(handle, 4, ref dispose, 1))
                    throw new Win32Exception(Marshal.GetLastWin32Error());
            }
        }
    }
}
