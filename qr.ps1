<#
.SYNOPSIS
    AutopilotAdder: show this PC's Windows Autopilot hardware hash as QR codes for the
    AutopilotAdder iOS app, which imports it into Intune (classic Windows Autopilot).

.DESCRIPTION
    Run during Windows setup (OOBE): press Shift+F10 and type

        powershell "irm https://ap.lshort.dk|iex"

    The hash is read from the same source as Get-WindowsAutopilotInfo, compressed and split
    over a few QR codes shown side by side. Scan them with the app, import, wait for
    the app to report "Profile assigned", then press Reboot here.

    The hash never leaves this PC except through the QR codes on screen: it is not written to
    disk and not sent over the network.

    QR payload, one per part:
        aphash:/1/?sn=<serial, URI-escaped>&p=<i>/<n>&id=<8 hex>&crc=<8 hex>&data=<chunk>
    The data chunks, joined in order, are base64(gzip(hash bytes)); crc is the CRC-32 of that
    joined base64 text; id ties the parts of one run together.

    MIT License, Copyright (c) 2026 the AutopilotAdder authors.
    Includes a port of the QR Code generator library by Project Nayuki (MIT License),
    https://www.nayuki.io/page/qr-code-generator-library; see the notice in the C# source below.
#>

$ErrorActionPreference = 'Stop'

# C# 5 only: Windows PowerShell 5.1's Add-Type compiles with the .NET Framework compiler.
$AutopilotAdderCSharp = @'
/*
 * QR Code generator library - byte-mode subset, ported to C# for AutopilotAdder.
 *
 * Copyright (c) Project Nayuki. (MIT License)
 * https://www.nayuki.io/page/qr-code-generator-library
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy of
 * this software and associated documentation files (the "Software"), to deal in
 * the Software without restriction, including without limitation the rights to
 * use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of
 * the Software, and to permit persons to whom the Software is furnished to do so,
 * subject to the following conditions:
 * - The above copyright notice and this permission notice shall be included in
 *   all copies or substantial portions of the Software.
 * - The Software is provided "as is", without warranty of any kind, express or
 *   implied, including but not limited to the warranties of merchantability,
 *   fitness for a particular purpose and noninfringement. In no event shall the
 *   authors or copyright holders be liable for any claim, damages or other
 *   liability, whether in an action of contract, tort or otherwise, arising from,
 *   out of or in connection with the Software or the use or other dealings in the
 *   Software.
 */
using System;
using System.Collections.Generic;
using System.Text;

namespace AutopilotAdder
{
    public sealed class QrCode
    {
        // Error correction levels by ordinal: 0 = L, 1 = M, 2 = Q, 3 = H.
        private static readonly int[] FormatBitsOfEcl = { 1, 0, 3, 2 };

        public readonly int Version;
        public readonly int Size;
        public readonly int Ecl;
        public readonly int Mask;
        private readonly bool[,] modules;   // [y, x], true = dark
        private bool[,] isFunction;

        /// UTF-8 text in byte mode, smallest version that fits, error correction at least `minEcl`
        /// (raised while the version stays the same).
        public static QrCode EncodeText(string text, int minEcl)
        {
            return EncodeBinary(Encoding.UTF8.GetBytes(text), minEcl);
        }

        public static QrCode EncodeBinary(byte[] data, int minEcl)
        {
            if (minEcl < 0 || minEcl > 3) throw new ArgumentException("Invalid error correction level");
            int ecl = minEcl;
            int version;
            int dataUsedBits;
            for (version = 1; ; version++)
            {
                int capacityBits = GetNumDataCodewords(version, ecl) * 8;
                dataUsedBits = 4 + (version < 10 ? 8 : 16) + data.Length * 8;
                if (dataUsedBits <= capacityBits) break;
                if (version >= 40) throw new ArgumentException("Data too long for one QR code: " + data.Length + " bytes");
            }
            for (int e = ecl + 1; e <= 3; e++)
            {
                if (dataUsedBits <= GetNumDataCodewords(version, e) * 8) ecl = e;
            }

            List<bool> bb = new List<bool>();
            AppendBits(bb, 0x4, 4);                                  // byte mode
            AppendBits(bb, data.Length, version < 10 ? 8 : 16);      // character count
            foreach (byte b in data) AppendBits(bb, b, 8);
            int dataCapacityBits = GetNumDataCodewords(version, ecl) * 8;
            AppendBits(bb, 0, Math.Min(4, dataCapacityBits - bb.Count));
            AppendBits(bb, 0, (8 - bb.Count % 8) % 8);
            for (int padByte = 0xEC; bb.Count < dataCapacityBits; padByte ^= 0xEC ^ 0x11)
                AppendBits(bb, padByte, 8);

            byte[] dataCodewords = new byte[bb.Count / 8];
            for (int i = 0; i < bb.Count; i++)
            {
                if (bb[i]) dataCodewords[i >> 3] |= (byte)(1 << (7 - (i & 7)));
            }
            return new QrCode(version, ecl, dataCodewords);
        }

        private QrCode(int ver, int ecl, byte[] dataCodewords)
        {
            Version = ver;
            Size = ver * 4 + 17;
            Ecl = ecl;
            modules = new bool[Size, Size];
            isFunction = new bool[Size, Size];

            DrawFunctionPatterns();
            DrawCodewords(AddEccAndInterleave(dataCodewords));

            int msk = 0;
            int minPenalty = int.MaxValue;
            for (int i = 0; i < 8; i++)
            {
                ApplyMask(i);
                DrawFormatBits(i);
                int penalty = GetPenaltyScore();
                if (penalty < minPenalty) { msk = i; minPenalty = penalty; }
                ApplyMask(i);   // undo (XOR)
            }
            Mask = msk;
            ApplyMask(msk);
            DrawFormatBits(msk);
            isFunction = null;
        }

        public bool GetModule(int x, int y)
        {
            return 0 <= x && x < Size && 0 <= y && y < Size && modules[y, x];
        }

        /// Rows of '1' (dark) and '0' (light), no quiet zone. For tests.
        public string ToText()
        {
            StringBuilder sb = new StringBuilder();
            for (int y = 0; y < Size; y++)
            {
                for (int x = 0; x < Size; x++) sb.Append(modules[y, x] ? '1' : '0');
                sb.Append('\n');
            }
            return sb.ToString();
        }

        private static void AppendBits(List<bool> bb, int val, int len)
        {
            for (int i = len - 1; i >= 0; i--) bb.Add(((val >> i) & 1) != 0);
        }

        private void DrawFunctionPatterns()
        {
            for (int i = 0; i < Size; i++)
            {
                SetFunctionModule(6, i, i % 2 == 0);
                SetFunctionModule(i, 6, i % 2 == 0);
            }
            DrawFinderPattern(3, 3);
            DrawFinderPattern(Size - 4, 3);
            DrawFinderPattern(3, Size - 4);

            int[] alignPatPos = GetAlignmentPatternPositions();
            int numAlign = alignPatPos.Length;
            for (int i = 0; i < numAlign; i++)
            {
                for (int j = 0; j < numAlign; j++)
                {
                    if (!(i == 0 && j == 0 || i == 0 && j == numAlign - 1 || i == numAlign - 1 && j == 0))
                        DrawAlignmentPattern(alignPatPos[i], alignPatPos[j]);
                }
            }
            DrawFormatBits(0);
            DrawVersion();
        }

        private void DrawFormatBits(int msk)
        {
            int data = FormatBitsOfEcl[Ecl] << 3 | msk;
            int rem = data;
            for (int i = 0; i < 10; i++) rem = (rem << 1) ^ ((rem >> 9) * 0x537);
            int bits = (data << 10 | rem) ^ 0x5412;

            for (int i = 0; i <= 5; i++) SetFunctionModule(8, i, GetBit(bits, i));
            SetFunctionModule(8, 7, GetBit(bits, 6));
            SetFunctionModule(8, 8, GetBit(bits, 7));
            SetFunctionModule(7, 8, GetBit(bits, 8));
            for (int i = 9; i < 15; i++) SetFunctionModule(14 - i, 8, GetBit(bits, i));

            for (int i = 0; i < 8; i++) SetFunctionModule(Size - 1 - i, 8, GetBit(bits, i));
            for (int i = 8; i < 15; i++) SetFunctionModule(8, Size - 15 + i, GetBit(bits, i));
            SetFunctionModule(8, Size - 8, true);   // always dark
        }

        private void DrawVersion()
        {
            if (Version < 7) return;
            int rem = Version;
            for (int i = 0; i < 12; i++) rem = (rem << 1) ^ ((rem >> 11) * 0x1F25);
            int bits = Version << 12 | rem;
            for (int i = 0; i < 18; i++)
            {
                bool bit = GetBit(bits, i);
                int a = Size - 11 + i % 3;
                int b = i / 3;
                SetFunctionModule(a, b, bit);
                SetFunctionModule(b, a, bit);
            }
        }

        private void DrawFinderPattern(int x, int y)
        {
            for (int dy = -4; dy <= 4; dy++)
            {
                for (int dx = -4; dx <= 4; dx++)
                {
                    int dist = Math.Max(Math.Abs(dx), Math.Abs(dy));
                    int xx = x + dx, yy = y + dy;
                    if (0 <= xx && xx < Size && 0 <= yy && yy < Size)
                        SetFunctionModule(xx, yy, dist != 2 && dist != 4);
                }
            }
        }

        private void DrawAlignmentPattern(int x, int y)
        {
            for (int dy = -2; dy <= 2; dy++)
                for (int dx = -2; dx <= 2; dx++)
                    SetFunctionModule(x + dx, y + dy, Math.Max(Math.Abs(dx), Math.Abs(dy)) != 1);
        }

        private void SetFunctionModule(int x, int y, bool isDark)
        {
            modules[y, x] = isDark;
            isFunction[y, x] = true;
        }

        private byte[] AddEccAndInterleave(byte[] data)
        {
            int numBlocks = NumErrorCorrectionBlocks[Ecl][Version];
            int blockEccLen = EccCodewordsPerBlock[Ecl][Version];
            int rawCodewords = GetNumRawDataModules(Version) / 8;
            int numShortBlocks = numBlocks - rawCodewords % numBlocks;
            int shortBlockLen = rawCodewords / numBlocks;

            byte[][] blocks = new byte[numBlocks][];
            byte[] rsDiv = ReedSolomonComputeDivisor(blockEccLen);
            for (int i = 0, k = 0; i < numBlocks; i++)
            {
                int datLen = shortBlockLen - blockEccLen + (i < numShortBlocks ? 0 : 1);
                byte[] dat = new byte[datLen];
                Array.Copy(data, k, dat, 0, datLen);
                k += datLen;
                byte[] block = new byte[shortBlockLen + 1];
                Array.Copy(dat, block, datLen);
                byte[] ecc = ReedSolomonComputeRemainder(dat, rsDiv);
                Array.Copy(ecc, 0, block, block.Length - blockEccLen, ecc.Length);
                blocks[i] = block;
            }

            byte[] result = new byte[rawCodewords];
            for (int i = 0, k = 0; i < blocks[0].Length; i++)
            {
                for (int j = 0; j < blocks.Length; j++)
                {
                    // Skip the padding byte in short blocks
                    if (i != shortBlockLen - blockEccLen || j >= numShortBlocks)
                    {
                        result[k] = blocks[j][i];
                        k++;
                    }
                }
            }
            return result;
        }

        private void DrawCodewords(byte[] data)
        {
            int i = 0;
            for (int right = Size - 1; right >= 1; right -= 2)
            {
                if (right == 6) right = 5;
                for (int vert = 0; vert < Size; vert++)
                {
                    for (int j = 0; j < 2; j++)
                    {
                        int x = right - j;
                        bool upward = ((right + 1) & 2) == 0;
                        int y = upward ? Size - 1 - vert : vert;
                        if (!isFunction[y, x] && i < data.Length * 8)
                        {
                            modules[y, x] = GetBit(data[i >> 3], 7 - (i & 7));
                            i++;
                        }
                    }
                }
            }
        }

        private void ApplyMask(int msk)
        {
            for (int y = 0; y < Size; y++)
            {
                for (int x = 0; x < Size; x++)
                {
                    bool invert;
                    switch (msk)
                    {
                        case 0: invert = (x + y) % 2 == 0; break;
                        case 1: invert = y % 2 == 0; break;
                        case 2: invert = x % 3 == 0; break;
                        case 3: invert = (x + y) % 3 == 0; break;
                        case 4: invert = (x / 3 + y / 2) % 2 == 0; break;
                        case 5: invert = x * y % 2 + x * y % 3 == 0; break;
                        case 6: invert = (x * y % 2 + x * y % 3) % 2 == 0; break;
                        case 7: invert = ((x + y) % 2 + x * y % 3) % 2 == 0; break;
                        default: throw new ArgumentException("Mask value out of range");
                    }
                    modules[y, x] ^= invert & !isFunction[y, x];
                }
            }
        }

        private int GetPenaltyScore()
        {
            int result = 0;
            for (int y = 0; y < Size; y++)
            {
                bool runColor = false;
                int runX = 0;
                int[] runHistory = new int[7];
                for (int x = 0; x < Size; x++)
                {
                    if (modules[y, x] == runColor)
                    {
                        runX++;
                        if (runX == 5) result += PenaltyN1;
                        else if (runX > 5) result++;
                    }
                    else
                    {
                        FinderPenaltyAddHistory(runX, runHistory);
                        if (!runColor) result += FinderPenaltyCountPatterns(runHistory) * PenaltyN3;
                        runColor = modules[y, x];
                        runX = 1;
                    }
                }
                result += FinderPenaltyTerminateAndCount(runColor, runX, runHistory) * PenaltyN3;
            }
            for (int x = 0; x < Size; x++)
            {
                bool runColor = false;
                int runY = 0;
                int[] runHistory = new int[7];
                for (int y = 0; y < Size; y++)
                {
                    if (modules[y, x] == runColor)
                    {
                        runY++;
                        if (runY == 5) result += PenaltyN1;
                        else if (runY > 5) result++;
                    }
                    else
                    {
                        FinderPenaltyAddHistory(runY, runHistory);
                        if (!runColor) result += FinderPenaltyCountPatterns(runHistory) * PenaltyN3;
                        runColor = modules[y, x];
                        runY = 1;
                    }
                }
                result += FinderPenaltyTerminateAndCount(runColor, runY, runHistory) * PenaltyN3;
            }
            for (int y = 0; y < Size - 1; y++)
            {
                for (int x = 0; x < Size - 1; x++)
                {
                    bool color = modules[y, x];
                    if (color == modules[y, x + 1] && color == modules[y + 1, x] && color == modules[y + 1, x + 1])
                        result += PenaltyN2;
                }
            }
            int dark = 0;
            for (int y = 0; y < Size; y++)
                for (int x = 0; x < Size; x++)
                    if (modules[y, x]) dark++;
            int total = Size * Size;
            int k = (Math.Abs(dark * 20 - total * 10) + total - 1) / total - 1;
            result += k * PenaltyN4;
            return result;
        }

        private int[] GetAlignmentPatternPositions()
        {
            if (Version == 1) return new int[0];
            int numAlign = Version / 7 + 2;
            int step = (Version * 8 + numAlign * 3 + 5) / (numAlign * 4 - 4) * 2;
            int[] result = new int[numAlign];
            result[0] = 6;
            for (int i = result.Length - 1, pos = Size - 7; i >= 1; i--, pos -= step) result[i] = pos;
            return result;
        }

        private static int GetNumRawDataModules(int ver)
        {
            int size = ver * 4 + 17;
            int result = size * size;
            result -= 8 * 8 * 3;
            result -= 15 * 2 + 1;
            result -= (size - 16) * 2;
            if (ver >= 2)
            {
                int numAlign = ver / 7 + 2;
                result -= (numAlign - 1) * (numAlign - 1) * 25;
                result -= (numAlign - 2) * 2 * 20;
                if (ver >= 7) result -= 6 * 3 * 2;
            }
            return result;
        }

        private static byte[] ReedSolomonComputeDivisor(int degree)
        {
            byte[] result = new byte[degree];
            result[degree - 1] = 1;
            int root = 1;
            for (int i = 0; i < degree; i++)
            {
                for (int j = 0; j < result.Length; j++)
                {
                    result[j] = (byte)ReedSolomonMultiply(result[j], root);
                    if (j + 1 < result.Length) result[j] ^= result[j + 1];
                }
                root = ReedSolomonMultiply(root, 0x02);
            }
            return result;
        }

        private static byte[] ReedSolomonComputeRemainder(byte[] data, byte[] divisor)
        {
            byte[] result = new byte[divisor.Length];
            foreach (byte b in data)
            {
                int factor = b ^ result[0];
                Array.Copy(result, 1, result, 0, result.Length - 1);
                result[result.Length - 1] = 0;
                for (int i = 0; i < result.Length; i++)
                    result[i] ^= (byte)ReedSolomonMultiply(divisor[i], factor);
            }
            return result;
        }

        private static int ReedSolomonMultiply(int x, int y)
        {
            int z = 0;
            for (int i = 7; i >= 0; i--)
            {
                z = (z << 1) ^ ((z >> 7) * 0x11D);
                z ^= ((y >> i) & 1) * x;
            }
            return z;
        }

        private static int GetNumDataCodewords(int ver, int ecl)
        {
            return GetNumRawDataModules(ver) / 8 - EccCodewordsPerBlock[ecl][ver] * NumErrorCorrectionBlocks[ecl][ver];
        }

        private int FinderPenaltyCountPatterns(int[] runHistory)
        {
            int n = runHistory[1];
            bool core = n > 0 && runHistory[2] == n && runHistory[3] == n * 3 && runHistory[4] == n && runHistory[5] == n;
            return (core && runHistory[0] >= n * 4 && runHistory[6] >= n ? 1 : 0)
                 + (core && runHistory[6] >= n * 4 && runHistory[0] >= n ? 1 : 0);
        }

        private int FinderPenaltyTerminateAndCount(bool currentRunColor, int currentRunLength, int[] runHistory)
        {
            if (currentRunColor)
            {
                FinderPenaltyAddHistory(currentRunLength, runHistory);
                currentRunLength = 0;
            }
            currentRunLength += Size;
            FinderPenaltyAddHistory(currentRunLength, runHistory);
            return FinderPenaltyCountPatterns(runHistory);
        }

        private void FinderPenaltyAddHistory(int currentRunLength, int[] runHistory)
        {
            if (runHistory[0] == 0) currentRunLength += Size;
            Array.Copy(runHistory, 0, runHistory, 1, runHistory.Length - 1);
            runHistory[0] = currentRunLength;
        }

        private static bool GetBit(int x, int i)
        {
            return ((x >> i) & 1) != 0;
        }

        private const int PenaltyN1 = 3;
        private const int PenaltyN2 = 3;
        private const int PenaltyN3 = 40;
        private const int PenaltyN4 = 10;

        private static readonly int[][] EccCodewordsPerBlock = new int[][] {
            new int[] {-1,  7, 10, 15, 20, 26, 18, 20, 24, 30, 18, 20, 24, 26, 30, 22, 24, 28, 30, 28, 28, 28, 28, 30, 30, 26, 28, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30},  // Low
            new int[] {-1, 10, 16, 26, 18, 24, 16, 18, 22, 22, 26, 30, 22, 22, 24, 24, 28, 28, 26, 26, 26, 26, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28},  // Medium
            new int[] {-1, 13, 22, 18, 26, 18, 24, 18, 22, 20, 24, 28, 26, 24, 20, 30, 24, 28, 28, 26, 30, 28, 30, 30, 30, 30, 28, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30},  // Quartile
            new int[] {-1, 17, 28, 22, 16, 22, 28, 26, 26, 24, 28, 24, 28, 22, 24, 24, 30, 28, 28, 26, 28, 30, 24, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30},  // High
        };

        private static readonly int[][] NumErrorCorrectionBlocks = new int[][] {
            new int[] {-1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 4,  4,  4,  4,  4,  6,  6,  6,  6,  7,  8,  8,  9,  9, 10, 12, 12, 12, 13, 14, 15, 16, 17, 18, 19, 19, 20, 21, 22, 24, 25},  // Low
            new int[] {-1, 1, 1, 1, 2, 2, 4, 4, 4, 5, 5,  5,  8,  9,  9, 10, 10, 11, 13, 14, 16, 17, 17, 18, 20, 21, 23, 25, 26, 28, 29, 31, 33, 35, 37, 38, 40, 43, 45, 47, 49},  // Medium
            new int[] {-1, 1, 1, 2, 2, 4, 4, 6, 6, 8, 8,  8, 10, 12, 16, 12, 17, 16, 18, 21, 20, 23, 23, 25, 27, 29, 34, 34, 35, 38, 40, 43, 45, 48, 51, 53, 56, 59, 62, 65, 68},  // Quartile
            new int[] {-1, 1, 1, 2, 4, 4, 4, 5, 6, 8, 8, 11, 11, 16, 16, 18, 16, 19, 21, 25, 25, 25, 34, 30, 32, 35, 37, 40, 42, 45, 48, 51, 54, 57, 60, 63, 66, 70, 74, 77, 81},  // High
        };
    }

    public static class Crc32
    {
        private static readonly uint[] Table = BuildTable();

        private static uint[] BuildTable()
        {
            uint[] t = new uint[256];
            for (uint n = 0; n < 256; n++)
            {
                uint c = n;
                for (int k = 0; k < 8; k++) c = (c & 1) != 0 ? 0xEDB88320u ^ (c >> 1) : c >> 1;
                t[n] = c;
            }
            return t;
        }

        public static uint Compute(byte[] data)
        {
            uint c = 0xFFFFFFFFu;
            foreach (byte b in data) c = Table[(c ^ b) & 0xFF] ^ (c >> 8);
            return c ^ 0xFFFFFFFFu;
        }
    }
}
'@

if (-not ('AutopilotAdder.QrCode' -as [type])) {
    Add-Type -TypeDefinition $AutopilotAdderCSharp -Language CSharp
}

# ---------------------------------------------------------------------------------------------
# Payload (pure - also used by the tests on macOS/Linux with pwsh)
# ---------------------------------------------------------------------------------------------

function New-AutopilotHashPayloads {
    param(
        [Parameter(Mandatory = $true)][string]$Serial,
        [Parameter(Mandatory = $true)][string]$HashBase64,
        [int]$ChunkSize = 900,
        [string]$BatchId
    )
    $hash = [Convert]::FromBase64String($HashBase64)
    $buffer = New-Object System.IO.MemoryStream
    $gzip = New-Object System.IO.Compression.GZipStream($buffer, [System.IO.Compression.CompressionMode]::Compress)
    $gzip.Write($hash, 0, $hash.Length)
    $gzip.Close()
    $data = [Convert]::ToBase64String($buffer.ToArray())

    if (-not $BatchId) {
        $BatchId = -join (1..8 | ForEach-Object { '{0:x}' -f (Get-Random -Maximum 16) })
    }
    $crc = '{0:x8}' -f [AutopilotAdder.Crc32]::Compute([Text.Encoding]::ASCII.GetBytes($data))
    $count = [int][Math]::Ceiling($data.Length / $ChunkSize)
    $sn = [Uri]::EscapeDataString($Serial)

    for ($i = 0; $i -lt $count; $i++) {
        $start = $i * $ChunkSize
        $chunk = $data.Substring($start, [Math]::Min($ChunkSize, $data.Length - $start))
        "aphash:/1/?sn=$sn&p=$($i + 1)/$count&id=$BatchId&crc=$crc&data=$chunk"
    }
}

# ---------------------------------------------------------------------------------------------
# Windows only: read the hash, draw the QR codes, show them
# ---------------------------------------------------------------------------------------------

function Get-AutopilotHashInfo {
    $devDetail = Get-CimInstance -Namespace 'root/cimv2/mdm/dmmap' -ClassName 'MDM_DevDetail_Ext01' `
        -Filter "InstanceID='Ext' AND ParentID='./DevDetail'"
    $bios = Get-CimInstance -ClassName 'Win32_BIOS'
    [pscustomobject]@{
        Serial     = ("" + $bios.SerialNumber).Trim()
        HashBase64 = $devDetail.DeviceHardwareData
    }
}

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# Windows only hands out the hardware hash (MDM_DevDetail_Ext01) to an elevated process.
# At OOBE, Shift+F10 is already elevated; on a desktop it usually isn't - offer to restart elevated.
function Request-Elevation {
    $text = "AutopilotAdder needs to run as administrator to read the hardware hash.`n`n" +
            "During Windows setup (Shift+F10) this is automatic. Here, Windows will ask for permission.`n`n" +
            "Restart as administrator now?"
    $answer = [System.Windows.Forms.MessageBox]::Show($text, 'AutopilotAdder - administrator needed',
        [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Information)
    if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    # Run from a file: restart that file. Run via irm | iex: fetch it again the same way.
    $arguments = if ($PSCommandPath) {
        @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    } else {
        @('-NoProfile', '-Command', 'irm https://ap.lshort.dk|iex')
    }
    try {
        Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -Verb RunAs | Out-Null
    } catch {
        [System.Windows.Forms.MessageBox]::Show("Not started as administrator. Open PowerShell with 'Run as administrator' and run the command again.",
            'AutopilotAdder') | Out-Null
    }
}

function New-QrBitmap {
    param([string]$Text, [int]$MaxPixels)
    $qr = [AutopilotAdder.QrCode]::EncodeText($Text, 1)   # at least ECC M
    $border = 4
    $modulesWide = $qr.Size + 2 * $border
    $scale = [Math]::Max(2, [Math]::Floor($MaxPixels / $modulesWide))
    $pixels = [int]($modulesWide * $scale)
    $bitmap = New-Object System.Drawing.Bitmap($pixels, $pixels)
    $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
    $graphics.Clear([System.Drawing.Color]::White)
    $black = [System.Drawing.Brushes]::Black
    for ($y = 0; $y -lt $qr.Size; $y++) {
        for ($x = 0; $x -lt $qr.Size; $x++) {
            if ($qr.GetModule($x, $y)) {
                $graphics.FillRectangle($black, [int](($x + $border) * $scale), [int](($y + $border) * $scale), [int]$scale, [int]$scale)
            }
        }
    }
    $graphics.Dispose()
    $bitmap
}

function Show-AutopilotHashQR {
    # DPI-aware, so Windows doesn't blur the QR codes by stretching the window on scaled displays.
    try {
        Add-Type -Namespace AutopilotAdder -Name Dpi -MemberDefinition '[DllImport("user32.dll")] public static extern bool SetProcessDPIAware();' -ErrorAction Stop
        [void][AutopilotAdder.Dpi]::SetProcessDPIAware()
    } catch { }
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()

    if (-not (Test-IsAdministrator)) {
        Request-Elevation
        return
    }
    try {
        $info = Get-AutopilotHashInfo
    } catch {
        $message = $_.Exception.Message
        if ($_.Exception -is [Microsoft.Management.Infrastructure.CimException] -and $message -match 'denied') {
            $message = 'Windows refused access to the hardware hash. Run PowerShell as administrator, or run this during Windows setup (Shift+F10).'
        } else {
            $message = "Could not read the hardware hash: $message"
        }
        [System.Windows.Forms.MessageBox]::Show($message, 'AutopilotAdder') | Out-Null
        return
    }
    if (-not $info.HashBase64) {
        [System.Windows.Forms.MessageBox]::Show('This PC did not report a hardware hash. Run this during Windows setup (OOBE) on a supported PC.', 'AutopilotAdder') | Out-Null
        return
    }

    $payloads = @(New-AutopilotHashPayloads -Serial $info.Serial -HashBase64 $info.HashBase64)
    $n = $payloads.Count

    # --- Layout: every QR code at once, as large as the screen allows ---------------------------
    $bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    # Pixel sizes below are for 100 % scaling; $ui scales them (fonts in points scale by themselves).
    $probe = [System.Drawing.Graphics]::FromHwnd([IntPtr]::Zero)
    $ui = [Math]::Max(1.0, $probe.DpiX / 96.0)
    $probe.Dispose()
    $px = { param([double]$v) [int][Math]::Round($v * $ui) }
    $headerHeight = & $px 250
    $footerHeight = & $px 100
    $captionHeight = if ($n -gt 1) { & $px 44 } else { 0 }
    $areaW = $bounds.Width - (& $px 80)
    $areaH = $bounds.Height - $headerHeight - $footerHeight - (& $px 20)
    $best = @{ Cell = 0; Cols = 1; Rows = 1 }
    for ($rows = 1; $rows -le $n; $rows++) {
        $cols = [Math]::Ceiling($n / $rows)
        $cell = [Math]::Min([Math]::Floor($areaW / $cols), [Math]::Floor($areaH / $rows) - $captionHeight)
        if ($cell -gt $best.Cell) { $best = @{ Cell = $cell; Cols = $cols; Rows = $rows } }
    }
    $gap = & $px 40
    $cardPad = & $px 10

    # Colours: soft blue-grey page, white cards (a QR code needs a light quiet zone around it).
    $page = [System.Drawing.Color]::FromArgb(233, 238, 245)
    $cardBorder = [System.Drawing.Color]::FromArgb(214, 222, 233)
    $accent = [System.Drawing.Color]::FromArgb(0, 103, 192)       # Windows 11 blue
    $ink = [System.Drawing.Color]::FromArgb(27, 27, 27)
    $muted = [System.Drawing.Color]::FromArgb(90, 98, 110)

    # One picture: a white card per code, "Part i of n" inside the card under the code.
    $sheetW = [int]($best.Cols * $best.Cell)
    $sheetH = [int]($best.Rows * ($best.Cell + $captionHeight))
    $sheet = New-Object System.Drawing.Bitmap($sheetW, $sheetH)
    $g = [System.Drawing.Graphics]::FromImage($sheet)
    $g.Clear($page)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
    $captionFont = New-Object System.Drawing.Font('Segoe UI Semibold', 15)
    $captionBrush = New-Object System.Drawing.SolidBrush($muted)
    $cardBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::White)
    $borderPen = New-Object System.Drawing.Pen($cardBorder, [single](& $px 1))
    $centered = New-Object System.Drawing.StringFormat
    $centered.Alignment = 'Center'
    $centered.LineAlignment = 'Center'
    $radius = & $px 18
    for ($i = 0; $i -lt $n; $i++) {
        $col = $i % $best.Cols
        $row = [Math]::Floor($i / $best.Cols)
        $inRow = [Math]::Min($best.Cols, $n - $row * $best.Cols)          # centre a short last row
        $cellX = ($best.Cols - $inRow) * $best.Cell / 2 + $col * $best.Cell
        $cellY = $row * ($best.Cell + $captionHeight)
        $cardX = [int]($cellX + $gap / 2)
        $cardY = [int]($cellY + $gap / 2)
        $cardW = [int]($best.Cell - $gap)
        $cardH = [int]($cardW + $captionHeight)

        $path = New-Object System.Drawing.Drawing2D.GraphicsPath
        $d = 2 * $radius
        $path.AddArc($cardX, $cardY, $d, $d, 180, 90)
        $path.AddArc($cardX + $cardW - $d, $cardY, $d, $d, 270, 90)
        $path.AddArc($cardX + $cardW - $d, $cardY + $cardH - $d, $d, $d, 0, 90)
        $path.AddArc($cardX, $cardY + $cardH - $d, $d, $d, 90, 90)
        $path.CloseFigure()
        $g.FillPath($cardBrush, $path)
        $g.DrawPath($borderPen, $path)
        $path.Dispose()

        $qr = New-QrBitmap -Text $payloads[$i] -MaxPixels ($cardW - 2 * $cardPad)
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::None
        $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::NearestNeighbor
        $g.DrawImage($qr, [int]($cardX + ($cardW - $qr.Width) / 2), [int]($cardY + ($cardW - $qr.Height) / 2), $qr.Width, $qr.Height)
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $qr.Dispose()
        if ($n -gt 1) {
            $rect = New-Object System.Drawing.RectangleF([single]$cardX, [single]($cardY + $cardW - (& $px 10)), [single]$cardW, [single]$captionHeight)
            $g.DrawString("Part $($i + 1) of $n", $captionFont, $captionBrush, $rect, $centered)
        }
    }
    $g.Dispose()

    # --- Window: everything centred ---------------------------------------------------------------
    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'AutopilotAdder'
    $form.FormBorderStyle = 'None'
    $form.WindowState = 'Maximized'
    $form.TopMost = $true
    $form.BackColor = $page
    $form.KeyPreview = $true

    # The AutopilotAdder app icon (128 px, rounded), drawn from the iOS app's AppIcon.png.
    $iconPng = [Convert]::FromBase64String(@'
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
ybp74/j///EY3/d6wrh6AAAAAElFTkSuQmCC
'@)
    $logoImage = [System.Drawing.Image]::FromStream((New-Object System.IO.MemoryStream(, $iconPng)))
    $form.Icon = [System.Drawing.Icon]::FromHandle(([System.Drawing.Bitmap]$logoImage).GetHicon())

    $header = New-Object System.Windows.Forms.Panel
    $header.Dock = 'Top'
    $header.Height = $headerHeight

    $title = New-Object System.Windows.Forms.Label
    $title.AutoSize = $true
    $title.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 22)
    $title.ForeColor = $ink
    $title.Text = 'Register this PC with Windows Autopilot'

    $logo = New-Object System.Windows.Forms.PictureBox
    $logo.Size = New-Object System.Drawing.Size((& $px 64), (& $px 64))
    $logo.SizeMode = 'Zoom'
    $logo.Image = $logoImage

    $codes = if ($n -eq 1) { 'the QR code' } else { "all $n QR codes" }
    # Steps stay left-aligned as a block (a centred numbered list is hard to read); the block is centred.
    $steps = New-Object System.Windows.Forms.Label
    $steps.AutoSize = $true
    $steps.Font = New-Object System.Drawing.Font('Segoe UI', 13)
    $steps.ForeColor = $ink
    $steps.Text = "1.  Open AutopilotAdder on your phone and point the camera at $codes below. Any order works.`n" +
                  "2.  In the app, choose the group tag and tap Register Device.`n" +
                  "3.  When the app shows Profile Assigned, press Reboot. Windows setup restarts with your Autopilot profile."

    $note = New-Object System.Windows.Forms.Label
    $note.AutoSize = $true
    $note.Font = New-Object System.Drawing.Font('Segoe UI', 11)
    $note.ForeColor = $muted
    $note.Text = "Serial number $($info.Serial)   -   These codes contain this PC's hardware hash. Don't share photos of them."

    $header.Controls.AddRange(@($logo, $title, $steps, $note))
    $header.Add_Resize({
        $w = $header.ClientSize.Width
        $y = & $px 24
        # Title row: app icon + title, centred together.
        $gap = & $px 16
        $rowH = [Math]::Max($logo.Height, $title.PreferredHeight)
        $x = [int](($w - ($logo.Width + $gap + $title.PreferredWidth)) / 2)
        $logo.Location = New-Object System.Drawing.Point($x, [int]($y + ($rowH - $logo.Height) / 2))
        $title.Location = New-Object System.Drawing.Point(($x + $logo.Width + $gap), [int]($y + ($rowH - $title.PreferredHeight) / 2))
        $y += $rowH + (& $px 12)
        foreach ($label in @($steps, $note)) {
            $label.Location = New-Object System.Drawing.Point([int](($w - $label.PreferredWidth) / 2), [int]$y)
            $y += $label.PreferredHeight + (& $px 12)
        }
    })

    $picture = New-Object System.Windows.Forms.PictureBox
    $picture.Dock = 'Fill'
    $picture.SizeMode = 'CenterImage'
    $picture.BackColor = $page
    $picture.Image = $sheet

    $footer = New-Object System.Windows.Forms.Panel
    $footer.Dock = 'Bottom'
    $footer.Height = $footerHeight

    $newButton = {
        param([string]$text, [bool]$primary)
        $b = New-Object System.Windows.Forms.Button
        $b.Text = $text
        $b.Size = New-Object System.Drawing.Size((& $px 200), (& $px 56))
        $b.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 13)
        $b.FlatStyle = 'Flat'
        $b.Cursor = [System.Windows.Forms.Cursors]::Hand
        if ($primary) {
            $b.BackColor = $accent
            $b.ForeColor = [System.Drawing.Color]::White
            $b.FlatAppearance.BorderSize = 0
            $b.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(0, 90, 170)
        } else {
            $b.BackColor = [System.Drawing.Color]::White
            $b.ForeColor = $ink
            $b.FlatAppearance.BorderColor = $cardBorder
            $b.FlatAppearance.BorderSize = 1
            $b.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(245, 247, 250)
        }
        $b
    }

    # Keyboard shortcuts, shown on the buttons: Esc = Close, R = Reboot.
    $confirmReboot = {
        $answer = [System.Windows.Forms.MessageBox]::Show(
            'Reboot now? Only do this after AutopilotAdder shows "Profile Assigned".',
            'AutopilotAdder', [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Question,
            [System.Windows.Forms.MessageBoxDefaultButton]::Button2)
        if ($answer -eq 'Yes') { Start-Process -FilePath 'shutdown.exe' -ArgumentList '/r /t 0' }
    }
    $close = & $newButton 'Close  (Esc)' $false
    $close.Add_Click({ $form.Close() })
    $reboot = & $newButton 'Reboot  (R)' $true
    $reboot.Add_Click({ & $confirmReboot })
    $footer.Controls.AddRange(@($close, $reboot))
    $footer.Add_Resize({
        $spacing = & $px 16
        $total = $close.Width + $spacing + $reboot.Width
        $x = [int](($footer.ClientSize.Width - $total) / 2)
        $y = [int](($footer.ClientSize.Height - $close.Height) / 2)
        $close.Location = New-Object System.Drawing.Point($x, $y)
        $reboot.Location = New-Object System.Drawing.Point(($x + $close.Width + $spacing), $y)
    })

    # KeyPreview is on, so these work whichever control has focus.
    $form.Add_KeyDown({
        param($sender, $e)
        if ($e.KeyCode -eq 'Escape') { $e.SuppressKeyPress = $true; $form.Close() }
        elseif ($e.KeyCode -eq 'R' -and -not $e.Control -and -not $e.Alt) { $e.SuppressKeyPress = $true; & $confirmReboot }
    })

    # Dock order: Fill must be added first so Top/Bottom take their space before it.
    $form.Controls.Add($picture)
    $form.Controls.Add($header)
    $form.Controls.Add($footer)
    [void]$form.ShowDialog()
    $sheet.Dispose()
}

# Tests dot-source this file with $AutopilotAdderNoRun = $true to use the functions only.
if (-not (Get-Variable -Name AutopilotAdderNoRun -ValueOnly -ErrorAction SilentlyContinue)) {
    Show-AutopilotHashQR
}
