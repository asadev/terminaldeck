using System.Reflection;
using System.Xml.Linq;
using TerminalDeck.Platform.Windows.Tests;
using TerminalDeck.Windows.Tests;

// The unchanged integration tests execute in this installed, signed test-only
// MSIX. The released keeper applies exactly the same caller checks as always.
if (args.Length != 1) return 2;
var cases = new (string Name, Func<Task> Run)[]
{
  (nameof(KeeperMcpTests) + "." + nameof(KeeperMcpTests.PermissionCheckedMcpUsesRealKeeperAndWorker), new KeeperMcpTests().PermissionCheckedMcpUsesRealKeeperAndWorker),
  (nameof(WorkerTests) + "." + nameof(WorkerTests.KeeperCrashAdoptsSameWorkerAndKeepsOutputBoundary), new WorkerTests().KeeperCrashAdoptsSameWorkerAndKeepsOutputBoundary),
  (nameof(WorkerTests) + "." + nameof(WorkerTests.PrivatePipeRejectsBadSecretAndOldInstance), new WorkerTests().PrivatePipeRejectsBadSecretAndOldInstance),
  (nameof(WorkerRecoveryTests) + "." + nameof(WorkerRecoveryTests.ExitedWorkerRetainsFinalFrameAcrossSupervisorRestartAndExplicitClose), new WorkerRecoveryTests().ExitedWorkerRetainsFinalFrameAcrossSupervisorRestartAndExplicitClose),
  (nameof(V3aKeeperTaskTests) + "." + nameof(V3aKeeperTaskTests.WindowReopenAndAbruptKeeperRestartKeepOneRunAndOneWorker), new V3aKeeperTaskTests().WindowReopenAndAbruptKeeperRestartKeepOneRunAndOneWorker),
  (nameof(ReviewFixWindowsTests) + "." + nameof(ReviewFixWindowsTests.M8KeeperKillKeepsTheSameWorkerAliveAndExplicitQuitEndsItsTree), new ReviewFixWindowsTests().M8KeeperKillKeepsTheSameWorkerAliveAndExplicitQuitEndsItsTree)
};
var grouped = typeof(KeeperMcpTests).Assembly.GetTypes().SelectMany(type => type.GetMethods().Where(method =>
  method.GetCustomAttributesData().Any(a => a.AttributeType.FullName == "Xunit.TraitAttribute" && a.ConstructorArguments.Count == 2 &&
    Equals(a.ConstructorArguments[0].Value, "Group") && Equals(a.ConstructorArguments[1].Value, "InstalledPackage")))
  .Select(method => type.Name + "." + method.Name)).Order().ToArray();
if (!grouped.SequenceEqual(cases.Select(c => c.Name).Order())) throw new InvalidOperationException("InstalledPackage group and packaged runner disagree.");
var results = new List<XElement>();
foreach (var test in cases)
{
  var passed = false;
  try { await test.Run(); passed = true; }
  catch (Exception error) { Console.Error.WriteLine(test.Name + ": " + error.GetType().Name); }
  results.Add(new XElement("UnitTestResult", new XAttribute("testName", test.Name), new XAttribute("outcome", passed ? "Passed" : "Failed")));
}
new XDocument(new XElement("TestRun", new XElement("Results", results))).Save(args[0]);
return results.All(r => (string?)r.Attribute("outcome") == "Passed") ? 0 : 1;
