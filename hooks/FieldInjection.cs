using System;
using System.Collections;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.Loader;

namespace PortHooks
{
	/// <summary>
	/// Marks an injected-field accessor whose IL body was rewritten by hooks/ModPrep.cs to back the field with an
	/// InjectedFieldSlot (ConditionalWeakTable). Read by FieldInjectionEmulation when Waylith.Injection runs.
	/// </summary>
	[AttributeUsage(AttributeTargets.Method)]
	public sealed class PortInjectedFieldAttribute : Attribute
	{
		public string SlotFieldName { get; }

		public bool InjectComponent { get; }

		public PortInjectedFieldAttribute(string slotFieldName, bool injectComponent)
		{
			SlotFieldName = slotFieldName;
			InjectComponent = injectComponent;
		}
	}

	/// <summary>Zero-argument initializer delegate for InjectedFieldSlot (lives in PortHooks so ModPrep needs no core-lib Func lookup).</summary>
	public delegate TField InjectedFieldInit0<out TField>();

	/// <summary>One-argument initializer delegate for InjectedFieldSlot.</summary>
	public delegate TField InjectedFieldInit1<in TTarget, out TField>(TTarget target);

	internal interface IPortComponentSlot
	{
		void ClearComponent(object target);

		void TryInjectComponent(object target, IEnumerable comps);
	}

	/// <summary>Heap box held per target instance in a ConditionalWeakTable so ref accessors return a real GC-tracked reference.</summary>
	public sealed class InjectedFieldBox<TField>
	{
		public TField Value;

		public InjectedFieldBox()
		{
		}

		public InjectedFieldBox(TField value)
		{
			Value = value;
		}
	}

	/// <summary>
	/// Per-field storage backing an emulated Waylith.Injection / Prepatcher injected field on stock CoreCLR.
	/// Lifetime matches a real instance field (collected with the target object via ConditionalWeakTable).
	/// </summary>
	public sealed class InjectedFieldSlot<TTarget, TField> : IPortComponentSlot
	{
		private readonly ConditionalWeakTable<object, InjectedFieldBox<TField>> table = new ConditionalWeakTable<object, InjectedFieldBox<TField>>();
		private readonly TField defaultValue;
		private readonly bool hasDefault;
		private readonly ConditionalWeakTable<object, InjectedFieldBox<TField>>.CreateValueCallback createBox;

		public InjectedFieldSlot()
		{
		}

		public InjectedFieldSlot(TField defaultValue)
		{
			this.defaultValue = defaultValue;
			this.hasDefault = true;
			this.createBox = _ => new InjectedFieldBox<TField>(this.defaultValue);
		}

		public InjectedFieldSlot(InjectedFieldInit0<TField> initializer)
		{
			if (initializer != null)
			{
				this.createBox = _ => new InjectedFieldBox<TField>(initializer());
			}
		}

		public InjectedFieldSlot(InjectedFieldInit1<TTarget, TField> initializer)
		{
			if (initializer != null)
			{
				this.createBox = key => new InjectedFieldBox<TField>(initializer((TTarget)key));
			}
		}

		public ref TField GetRef(TTarget target)
		{
			if (target == null)
			{
				throw new NullReferenceException();
			}
			if (createBox != null)
			{
				return ref table.GetValue(target, createBox).Value;
			}
			return ref table.GetOrCreateValue(target).Value;
		}

		public TField Get(TTarget target)
		{
			if (target == null)
			{
				throw new NullReferenceException();
			}
			if (table.TryGetValue(target, out InjectedFieldBox<TField> box))
			{
				return box.Value;
			}
			if (createBox != null)
			{
				return hasDefault ? defaultValue : table.GetValue(target, createBox).Value;
			}
			return default;
		}

		public void Set(TTarget target, TField value)
		{
			if (target == null)
			{
				throw new NullReferenceException();
			}
			if (!table.TryGetValue(target, out InjectedFieldBox<TField> box))
			{
				box = table.GetOrCreateValue(target);
			}
			box.Value = value;
		}

		void IPortComponentSlot.ClearComponent(object target)
		{
			if (target is TTarget && table.TryGetValue(target, out InjectedFieldBox<TField> box))
			{
				box.Value = default;
			}
		}

		void IPortComponentSlot.TryInjectComponent(object target, IEnumerable comps)
		{
			if (!(target is TTarget) || comps == null)
			{
				return;
			}
			if (table.TryGetValue(target, out InjectedFieldBox<TField> existing) && existing.Value != null)
			{
				return;
			}
			foreach (object item in comps)
			{
				if (item is TField found)
				{
					if (!table.TryGetValue(target, out InjectedFieldBox<TField> box))
					{
						box = table.GetOrCreateValue(target);
					}
					box.Value = found;
					break;
				}
			}
		}
	}

	/// <summary>
	/// Hooks Waylith.Injection.InjectionProcessor.Process when Waylith.Injection.dll is present (1.7.4995+):
	/// accessors prepared by ModPrep are already backed by InjectedFieldSlot, so this verifies them, wires up any
	/// [InjectComponent] sites (ThingWithComps.InitializeComps, Map/World/Game.FillComponents), and suppresses
	/// Waylith's "field injection is turned off" error when every requested field is emulated.
	/// Uses reflection only so PortHooks.dll stays compatible with older 1.7 builds that have no Waylith.Injection.dll.
	/// </summary>
	internal static class FieldInjectionEmulation
	{
		private sealed class ComponentEntry
		{
			public readonly FieldInfo ListField;
			public readonly IPortComponentSlot Slot;

			public ComponentEntry(FieldInfo listField, IPortComponentSlot slot)
			{
				ListField = listField;
				Slot = slot;
			}
		}

		private static HarmonyLib.Harmony harmony;
		private static Assembly injectionAssembly;
		private static FieldInfo gateField;
		private static MethodInfo collectMethod;
		private static Type requestType;
		private static FieldInfo reqOwner, reqGetter, reqSetter, reqTarget, reqFieldType, reqInjectComponent;
		private static MethodInfo logMessage, logError;
		private static MethodInfo findSiteMethod;
		private static PropertyInfo siteInitializeProp, siteListProp;

		private static readonly object componentGate = new object();
		private static readonly ConcurrentDictionary<MethodBase, ComponentEntry[]> componentHooks = new ConcurrentDictionary<MethodBase, ComponentEntry[]>();

		public static void Start(HarmonyLib.Harmony h)
		{
			try
			{
				string path = Path.Combine(AppContext.BaseDirectory, "Waylith.Injection.dll");
				if (!File.Exists(path))
				{
					return;
				}
				harmony = h;
				injectionAssembly = AppDomain.CurrentDomain.GetAssemblies().FirstOrDefault(a => !a.IsDynamic && a.GetName().Name == "Waylith.Injection")
					?? AssemblyLoadContext.Default.LoadFromAssemblyPath(path);
				const BindingFlags anyStatic = BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Static;
				const BindingFlags anyInst = BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance;

				Type processor = injectionAssembly.GetType("Waylith.Injection.InjectionProcessor");
				MethodInfo process = processor?.GetMethod("Process", anyStatic, null, new[] { typeof(IReadOnlyList<Assembly>) }, null);
				if (process == null)
				{
					Console.WriteLine("[port17] field injection: Waylith.Injection.InjectionProcessor.Process not found");
					return;
				}
				gateField = processor.GetField("gate", anyStatic);
				requestType = processor.GetNestedType("Request", BindingFlags.NonPublic | BindingFlags.Public);
				collectMethod = processor.GetMethod("Collect", anyStatic);
				if (gateField == null || requestType == null || collectMethod == null)
				{
					Console.WriteLine("[port17] field injection: Waylith.Injection internals changed; skipping hook");
					return;
				}
				reqOwner = requestType.GetField("Owner", anyInst);
				reqGetter = requestType.GetField("Getter", anyInst);
				reqSetter = requestType.GetField("Setter", anyInst);
				reqTarget = requestType.GetField("Target", anyInst);
				reqFieldType = requestType.GetField("FieldType", anyInst);
				reqInjectComponent = requestType.GetField("InjectComponent", anyInst);

				Type logType = injectionAssembly.GetType("Waylith.Injection.InjectionLog");
				logMessage = logType?.GetMethod("Message", anyStatic, null, new[] { typeof(string) }, null);
				logError = logType?.GetMethod("Error", anyStatic, null, new[] { typeof(string) }, null);

				Type sitesType = injectionAssembly.GetType("Waylith.Injection.ComponentInjectionSites");
				findSiteMethod = sitesType?.GetMethod("Find", anyStatic);
				Type siteType = sitesType?.GetNestedType("Site", BindingFlags.NonPublic | BindingFlags.Public);
				siteInitializeProp = siteType?.GetProperty("Initialize", anyInst);
				siteListProp = siteType?.GetProperty("List", anyInst);

				harmony.Patch(process, prefix: new HarmonyLib.HarmonyMethod(typeof(FieldInjectionEmulation), nameof(BeforeProcess)));
				Console.WriteLine("[port17] field injection: emulation hook installed for Waylith.Injection");
			}
			catch (Exception e)
			{
				Console.WriteLine("[port17] field injection: hook failed to install: " + e);
			}
		}

		private static bool BeforeProcess(IReadOnlyList<Assembly> assemblies)
		{
			if (WaylithClr.FieldInjection.IsSupported || assemblies == null)
			{
				return true;
			}
			try
			{
				IList requests = (IList)Activator.CreateInstance(typeof(List<>).MakeGenericType(requestType));
				object gate = gateField.GetValue(null);
				lock (gate)
				{
					foreach (Assembly asm in assemblies.Distinct())
					{
						collectMethod.Invoke(null, new object[] { asm, requests });
					}
				}
				if (requests.Count == 0)
				{
					return false;
				}
				var emulated = new List<string>();
				var unhandled = new List<string>();
				foreach (object req in requests)
				{
					string owner = reqOwner.GetValue(req) as string ?? "?";
					MethodInfo getter = reqGetter.GetValue(req) as MethodInfo;
					MethodInfo setter = reqSetter.GetValue(req) as MethodInfo;
					Type target = reqTarget.GetValue(req) as Type;
					Type fieldType = reqFieldType.GetValue(req) as Type;
					bool injectComp = reqInjectComponent != null && (bool)reqInjectComponent.GetValue(req);

					PortInjectedFieldAttribute getterAttr = getter?.GetCustomAttribute<PortInjectedFieldAttribute>(false);
					bool setterOk = setter == null || setter.GetCustomAttribute<PortInjectedFieldAttribute>(false) != null;
					if (getterAttr == null || !setterOk)
					{
						unhandled.Add(owner);
						continue;
					}
					if (injectComp)
					{
						if (!WireComponentSite(getter, getterAttr, target, fieldType, owner, out string error))
						{
							unhandled.Add(owner + " (" + error + ")");
							continue;
						}
					}
					emulated.Add(owner);
				}
				if (emulated.Count > 0)
				{
					string summary = "emulated " + emulated.Count + " injected field(s) via ConditionalWeakTable.";
					logMessage?.Invoke(null, new object[] { summary });
					Console.WriteLine("[port17] field injection: " + summary + " [" + string.Join(", ", emulated) + "]");
				}
				if (unhandled.Count > 0)
				{
					string msg = unhandled.Count + " injected field(s) could not be emulated (" + emulated.Count + " emulated): " + string.Join(", ", unhandled);
					logError?.Invoke(null, new object[] { msg });
					Console.WriteLine("[port17] field injection: ERROR: " + msg);
				}
				return false;
			}
			catch (Exception e)
			{
				Console.WriteLine("[port17] field injection: emulation error, falling back to Waylith.Injection: " + e);
				return true;
			}
		}

		private static bool WireComponentSite(MethodInfo getter, PortInjectedFieldAttribute attr, Type target, Type fieldType, string owner, out string error)
		{
			error = null;
			if (findSiteMethod == null || siteInitializeProp == null || siteListProp == null)
			{
				error = "ComponentInjectionSites reflection unavailable";
				return false;
			}
			FieldInfo slotField = getter.DeclaringType?.GetField(attr.SlotFieldName, BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic);
			if (slotField == null)
			{
				error = "slot field " + attr.SlotFieldName + " not found";
				return false;
			}
			if (!(slotField.GetValue(null) is IPortComponentSlot slot))
			{
				error = "slot field " + attr.SlotFieldName + " is not an IPortComponentSlot";
				return false;
			}
			object[] args = new object[] { target, fieldType, null };
			object siteObj = findSiteMethod.Invoke(null, args);
			if (siteObj == null)
			{
				error = args[2] as string ?? "no component injection site";
				return false;
			}
			MethodInfo initMethod = siteInitializeProp.GetValue(siteObj) as MethodInfo;
			FieldInfo listField = siteListProp.GetValue(siteObj) as FieldInfo;
			if (initMethod == null || listField == null)
			{
				error = "incomplete component injection site";
				return false;
			}
			RegisterComponentHook(initMethod, listField, slot);
			Console.WriteLine("[port17] field injection: wired [InjectComponent] " + owner + " -> " + initMethod.DeclaringType?.Name + "." + initMethod.Name);
			return true;
		}

		private static void RegisterComponentHook(MethodInfo initMethod, FieldInfo listField, IPortComponentSlot slot)
		{
			bool needPatch;
			lock (componentGate)
			{
				if (componentHooks.TryGetValue(initMethod, out ComponentEntry[] existing))
				{
					var next = new ComponentEntry[existing.Length + 1];
					Array.Copy(existing, next, existing.Length);
					next[existing.Length] = new ComponentEntry(listField, slot);
					componentHooks[initMethod] = next;
					needPatch = false;
				}
				else
				{
					componentHooks[initMethod] = new[] { new ComponentEntry(listField, slot) };
					needPatch = true;
				}
			}
			if (needPatch)
			{
				harmony.Patch(
					initMethod,
					prefix: new HarmonyLib.HarmonyMethod(typeof(FieldInjectionEmulation), nameof(BeforeInitComponents)),
					postfix: new HarmonyLib.HarmonyMethod(typeof(FieldInjectionEmulation), nameof(AfterInitComponents)));
			}
		}

		private static void BeforeInitComponents(object __instance, MethodBase __originalMethod)
		{
			if (__instance == null || !componentHooks.TryGetValue(__originalMethod, out ComponentEntry[] entries))
			{
				return;
			}
			for (int i = 0; i < entries.Length; i++)
			{
				entries[i].Slot.ClearComponent(__instance);
			}
		}

		private static void AfterInitComponents(object __instance, MethodBase __originalMethod)
		{
			if (__instance == null || !componentHooks.TryGetValue(__originalMethod, out ComponentEntry[] entries))
			{
				return;
			}
			for (int i = 0; i < entries.Length; i++)
			{
				ComponentEntry entry = entries[i];
				IEnumerable comps = entry.ListField.GetValue(__instance) as IEnumerable;
				entry.Slot.TryInjectComponent(__instance, comps);
			}
		}
	}
}
