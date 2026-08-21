// ============================================================================
// File : TypingEngine.cs
// Role : P/Invoke bridge between C# and the TypingEngine.dll assembly backend.
//
// Every extern method here maps 1-to-1 to an EXPORT in TypingEngine.asm.
// CallingConvention.StdCall matches the STDCALL convention used in the .asm.
// CharSet.Ansi matches the plain BYTE strings stored in the .asm data segment.
//
// IMPORTANT: The C# project is compiled as x86 (PlatformTarget=x86 in .csproj)
// because TypingEngine.dll is a 32-bit MASM binary.  A 64-bit host process
// cannot load a 32-bit DLL via P/Invoke.
// ============================================================================

using System;
using System.Runtime.InteropServices;
using System.Text;

namespace TypingSpeedTesterGUI
{
    /// <summary>
    /// Static wrapper around the six functions exported by TypingEngine.dll.
    /// All methods are safe to call from any thread; the DLL has no global
    /// mutable state except the PRNG seed (written only by Randomize).
    /// </summary>
    internal static class TypingEngine
    {
        private const string DllName = "TypingEngine.dll";

        // ── Raw P/Invoke declarations ─────────────────────────────────────────

        /// <summary>Seeds the internal LCG PRNG. Call once at startup.</summary>
        [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
        private static extern void TST_Randomize();

        /// <summary>
        /// Fills <paramref name="pBuf"/> with a randomly chosen sentence.
        /// </summary>
        /// <param name="difficulty">1=Easy, 2=Medium, 3=Hard</param>
        /// <param name="pBuf">Pointer to a caller-owned byte buffer.</param>
        /// <param name="bufLen">Size of that buffer in bytes.</param>
        /// <returns>Number of characters written, not counting the null.</returns>
        [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
        private static extern int TST_GetSentence(
            int    difficulty,
            IntPtr pBuf,
            int    bufLen);

        /// <param name="charCount">Total characters typed.</param>
        /// <param name="elapsedSec">Seconds elapsed (clamped to min 1).</param>
        /// <returns>WPM as integer.</returns>
        [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
        private static extern int TST_CalcWPM(int charCount, int elapsedSec);

        /// <param name="pTyped">Pointer to typed string (ANSI, null-terminated).</param>
        /// <param name="pOrig"> Pointer to original sentence (ANSI, null-terminated).</param>
        /// <param name="mode">  1=Normal/Live  2=Countdown</param>
        /// <returns>Accuracy 0-100.</returns>
        [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
        private static extern int TST_CalcAccuracy(
            IntPtr pTyped,
            IntPtr pOrig,
            int    mode);

        /// <summary>
        /// Must be called AFTER <see cref="GetAccuracy"/> because it reuses
        /// internal state (correctChars, typedLen, origLen) set by that call.
        /// </summary>
        [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
        private static extern int TST_CountMistakes(
            IntPtr pTyped,
            IntPtr pOrig,
            int    mode);

        /// <param name="wpm">Words per minute.</param>
        /// <returns>0=Poor, 1=Average, 2=Good, 3=Excellent</returns>
        [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
        private static extern int TST_GetRating(int wpm);

        // ── Public managed wrappers ───────────────────────────────────────────
        // These hide the IntPtr / Marshal complexity from the rest of the app.

        /// <summary>Seed the PRNG. Call once from App.OnStartup.</summary>
        public static void Randomize() => TST_Randomize();

        /// <summary>
        /// Returns a random sentence string for the given difficulty.
        /// </summary>
        public static string GetSentence(int difficulty)
        {
            // Allocate an unmanaged buffer, call the DLL, then marshal back.
            const int bufSize = 256;
            IntPtr buf = Marshal.AllocHGlobal(bufSize);
            try
            {
                TST_GetSentence(difficulty, buf, bufSize);
                // Marshal.PtrToStringAnsi reads until the null terminator.
                return Marshal.PtrToStringAnsi(buf) ?? string.Empty;
            }
            finally
            {
                Marshal.FreeHGlobal(buf);
            }
        }

        /// <summary>Calculates WPM using the assembly engine.</summary>
        public static int GetWPM(int charCount, int elapsedSec)
            => TST_CalcWPM(charCount, elapsedSec);

        /// <summary>
        /// Calculates accuracy.  Pins managed strings into unmanaged memory,
        /// passes pointers to the DLL, then unpins immediately.
        /// mode: 1=Normal/Live  2=Countdown
        /// </summary>
        public static int GetAccuracy(string typed, string original, int mode)
        {
            // GCHandle.Alloc with Pinned prevents the GC from moving the arrays
            // while the unmanaged DLL is reading them.
            byte[] typedBytes = Encoding.ASCII.GetBytes(typed + "\0");
            byte[] origBytes  = Encoding.ASCII.GetBytes(original + "\0");

            var hTyped = GCHandle.Alloc(typedBytes, GCHandleType.Pinned);
            var hOrig  = GCHandle.Alloc(origBytes,  GCHandleType.Pinned);
            try
            {
                return TST_CalcAccuracy(
                    hTyped.AddrOfPinnedObject(),
                    hOrig.AddrOfPinnedObject(),
                    mode);
            }
            finally
            {
                hTyped.Free();
                hOrig.Free();
            }
        }

        /// <summary>
        /// Counts mistakes.  Must be called AFTER <see cref="GetAccuracy"/>.
        /// </summary>
        public static int GetMistakes(string typed, string original, int mode)
        {
            byte[] typedBytes = Encoding.ASCII.GetBytes(typed + "\0");
            byte[] origBytes  = Encoding.ASCII.GetBytes(original + "\0");

            var hTyped = GCHandle.Alloc(typedBytes, GCHandleType.Pinned);
            var hOrig  = GCHandle.Alloc(origBytes,  GCHandleType.Pinned);
            try
            {
                return TST_CountMistakes(
                    hTyped.AddrOfPinnedObject(),
                    hOrig.AddrOfPinnedObject(),
                    mode);
            }
            finally
            {
                hTyped.Free();
                hOrig.Free();
            }
        }

        /// <summary>Returns rating string for display.</summary>
        public static string GetRating(int wpm)
        {
            return TST_GetRating(wpm) switch
            {
                0 => "Poor       (< 20 WPM - keep practising!)",
                1 => "Average    (20-39 WPM - getting there!)",
                2 => "Good       (40-59 WPM - nice work!)",
                3 => "Excellent  (60+ WPM   - outstanding!)",
                _ => "Unknown"
            };
        }
    }
}
