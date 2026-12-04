// mdtables-diff：两份同名 .NET 程序集的元数据表逐行并排比对（原始字节 + 常见表的语义描述）；
// 第三个参数给文件偏移（hex）时，把它定位到"哪张表第几行"（偏移来自 scripts/metadiff.py 的输出）。
// 游戏版本升级规程（docs/GAME-VERSION-UPGRADE.md §3）的判据：预期差异只有 AssemblyRef 的版本行
// （游戏程序集把 build 编进了 AssemblyVersion）；出现 TypeRef/MemberRef/MethodDef 行 = 引擎 API
// 面变了。只读分析。
// 用法：dotnet run -c Release --project scripts/mdtables-diff -- <old.dll> <new.dll> [文件偏移(hex)]
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Reflection.Metadata;
using System.Reflection.Metadata.Ecma335;
using System.Reflection.PortableExecutable;

static class Program
{
    static int Main(string[] args)
    {
        string oldPath = args[0], newPath = args[1];
        int probe = args.Length > 2 ? Convert.ToInt32(args[2], 16) : -1;
        _currentPath = oldPath;
        using var oldStream = File.OpenRead(oldPath);
        using var newStream = File.OpenRead(newPath);
        using var oldPe = new PEReader(oldStream);
        using var newPe = new PEReader(newStream);
        var oldMd = oldPe.GetMetadataReader();
        var newMd = newPe.GetMetadataReader();

        if (probe >= 0)
        {
            var (table, row) = Locate(oldPe, oldMd, probe);
            Console.WriteLine($"old: file 0x{probe:x} -> table {table} row {row}");
            Describe(oldMd, table, row);
            var (table2, row2) = Locate(newPe, newMd, probe);
            Console.WriteLine($"new: file 0x{probe:x} -> table {table2} row {row2}");
            Describe(newMd, table2, row2);
        }

        // 全表并排比对：每行按原始字节 + 语义描述
        int diffs = 0;
        for (int t = 0; t <= 0x2C; t++)
        {
            var table = (TableIndex)t;
            int oc = Rows(oldMd, table), nc = Rows(newMd, table);
            if (oc == 0 && nc == 0) continue;
            int osz = oldMd.GetTableRowSize(table), nsz = newMd.GetTableRowSize(table);
            if (oc != nc) { Console.WriteLine($"{table}: row count {oc} -> {nc}"); diffs++; }
            int oOff = oldMd.GetTableMetadataOffset(table), nOff = newMd.GetTableMetadataOffset(table);
            for (int r = 1; r <= Math.Min(oc, nc); r++)
            {
                _currentPath = oldPath;
                var ob = RowBytes(oldPe, oOff + (r - 1) * osz, osz);
                _currentPath = newPath;
                var nb = RowBytes(newPe, nOff + (r - 1) * nsz, nsz);
                if (!ob.SequenceEqual(nb))
                {
                    diffs++;
                    Console.WriteLine($"{table} row {r}: old {Hex(ob)} new {Hex(nb)}");
                    Console.WriteLine("   old: " + Describe(oldMd, table, r));
                    Console.WriteLine("   new: " + Describe(newMd, table, r));
                }
            }
        }
        Console.WriteLine(diffs == 0 ? "all table rows identical" : $"{diffs} differing table rows");
        return 0;
    }

    static int Rows(MetadataReader md, TableIndex t) => md.GetTableRowCount(t);

    static (TableIndex, int) Locate(PEReader pe, MetadataReader md, int fileOffset)
    {
        int mdFile = FileOffset(pe, pe.PEHeaders.CorHeader!.MetadataDirectory.RelativeVirtualAddress);
        for (int t = 0; t <= 0x2C; t++)
        {
            var table = (TableIndex)t;
            int rows = Rows(md, table);
            if (rows == 0) continue;
            int start = mdFile + md.GetTableMetadataOffset(table);
            int size = md.GetTableRowSize(table);
            if (fileOffset >= start && fileOffset < start + rows * size)
                return (table, (fileOffset - start) / size + 1);
        }
        return (TableIndex.Module, 0);
    }

    // 行字节按文件偏移直接从整文件读（PE 的节映射在 System.Reflection.Metadata 里绕不出来，整读最直接）
    static byte[] RowBytes(PEReader pe, int metadataOffset, int size)
    {
        var all = File.ReadAllBytes(_currentPath);
        int mdFile = FileOffset(pe, pe.PEHeaders.CorHeader!.MetadataDirectory.RelativeVirtualAddress);
        return all.AsSpan(mdFile + metadataOffset, size).ToArray();
    }

    static string _currentPath;

    static int FileOffset(PEReader pe, int rva)
    {
        int section = pe.PEHeaders.GetContainingSectionIndex(rva);
        var s = pe.PEHeaders.SectionHeaders[section];
        return s.PointerToRawData + (rva - s.VirtualAddress);
    }

    static string Hex(byte[] b) => string.Concat(b.Select(x => x.ToString("x2")));

    static string Describe(MetadataReader md, TableIndex table, int row)
    {
        try
        {
            switch (table)
            {
                case TableIndex.AssemblyRef: { var h = md.GetAssemblyReference(MetadataTokens.AssemblyReferenceHandle(row)); var n = md.GetString(h.Name); return $"AssemblyRef {n} {h.Version}"; }
                case TableIndex.TypeRef: { var h = md.GetTypeReference(MetadataTokens.TypeReferenceHandle(row)); return $"TypeRef {md.GetString(h.Namespace)}.{md.GetString(h.Name)}"; }
                case TableIndex.MemberRef: { var h = md.GetMemberReference(MetadataTokens.MemberReferenceHandle(row)); var p = h.Parent; string par = p.Kind == HandleKind.TypeReference ? md.GetString(md.GetTypeReference((TypeReferenceHandle)p).Name) : p.Kind == HandleKind.TypeDefinition ? md.GetString(md.GetTypeDefinition((TypeDefinitionHandle)p).Name) : p.Kind == HandleKind.TypeSpecification ? "<typespec>" : "?"; return $"MemberRef {par}::{md.GetString(h.Name)}"; }
                case TableIndex.TypeDef: { var h = md.GetTypeDefinition(MetadataTokens.TypeDefinitionHandle(row)); return $"TypeDef {md.GetString(h.Namespace)}.{md.GetString(h.Name)}"; }
                case TableIndex.MethodDef: { var h = md.GetMethodDefinition(MetadataTokens.MethodDefinitionHandle(row)); return $"MethodDef {md.GetString(h.Name)} rva=0x{h.RelativeVirtualAddress:x}"; }
                case TableIndex.Field: { var h = md.GetFieldDefinition(MetadataTokens.FieldDefinitionHandle(row)); return $"Field {md.GetString(h.Name)}"; }
                case TableIndex.CustomAttribute: { var h = md.GetCustomAttribute(MetadataTokens.CustomAttributeHandle(row)); var v = md.GetBlobBytes(h.Value); return $"CustomAttribute parent={h.Parent} type={h.Constructor.Kind} value={Hex(v)}"; }
                default: return $"{table} row {row} (no description)";
            }
        }
        catch (Exception e) { return $"{table} row {row}: describe failed: {e.GetType().Name}: {e.Message}"; }
    }
}
