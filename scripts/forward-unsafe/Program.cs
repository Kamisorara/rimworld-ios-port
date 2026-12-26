using System;
using System.Linq;
using Mono.Cecil;

// Mods built against RimWorld's Mono take System.Runtime.CompilerServices.Unsafe "from mscorlib". The official
// mscorlib facade has no forward for it, so such a reference throws TypeLoadException: Adaptive Storage Framework
// counts an item, fails before storing it, and the storage building is left invisible with an inspect-string error.
// This adds the missing forward, to the assembly that RuntimeHelpers is forwarded to (System.Private.CoreLib).
//
// The other forwards and the identity (name, version, public key) stay. The output is plain IL, without the
// facade's ReadyToRun header; the strong-name signature is not renewed, and CoreCLR does not check it.
//
//   forward-unsafe <official mscorlib.dll> <output dll>
//
// The output is prebuilt/mscorlib.dll, which host/build-ipa.sh (6.05) puts in the app. Run it again whenever that
// file is replaced by a newer runtime's.
internal static class Program
{
    private const string Namespace = "System.Runtime.CompilerServices";

    private static int Main(string[] args)
    {
        if (args.Length != 2)
        {
            Console.WriteLine("usage: forward-unsafe <official mscorlib.dll> <output dll>");
            return 2;
        }
        string[] before;
        using (ModuleDefinition module = ModuleDefinition.ReadModule(args[0], new ReaderParameters { InMemory = true }))
        {
            before = Forwards(module);
            if (module.ExportedTypes.Any(type => type.FullName == Namespace + ".Unsafe"))
            {
                Console.WriteLine("forward-unsafe: " + args[0] + " already forwards Unsafe; nothing written");
                return 0;
            }
            ExportedType like = module.ExportedTypes.First(type => type.FullName == Namespace + ".RuntimeHelpers");
            module.ExportedTypes.Add(new ExportedType(Namespace, "Unsafe", module, like.Scope) { Attributes = like.Attributes });
            module.Attributes = ModuleAttributes.ILOnly | (module.Attributes & ModuleAttributes.StrongNameSigned);
            module.Architecture = TargetArchitecture.I386; // with ILOnly: any processor
            module.Write(args[1]);
        }
        using (ModuleDefinition written = ModuleDefinition.ReadModule(args[1]))
        {
            string[] after = Forwards(written);
            string[] added = after.Except(before).ToArray();
            if (before.Except(after).Any() || added.Length != 1)
            {
                Console.WriteLine("forward-unsafe: the output's forwards are not the input's plus one");
                return 1;
            }
            Console.WriteLine("forward-unsafe: " + before.Length + " -> " + after.Length + " forwards, added " + added[0]);
        }
        return 0;
    }

    private static string[] Forwards(ModuleDefinition module)
    {
        return module.ExportedTypes.Select(type => type.FullName + " -> " + type.Scope.Name).ToArray();
    }
}
