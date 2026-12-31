using System.Diagnostics;
using System.Text;
using TerminalDeck.Core.Remote;

namespace TerminalDeck.Core.Tests.Remote;

[Collection("Android tool inventory")]
public sealed class AndroidInventoryEncodingTests
{
  [Fact]
  public void Inventory_command_declares_utf8_for_native_adb_text()
  {
    var start=AndroidDeviceList.Command(TestPython.Executable,[]);
    Assert.Equal(Encoding.UTF8.WebName,start.StandardOutputEncoding?.WebName);
    Assert.Equal(Encoding.UTF8.WebName,start.StandardErrorEncoding?.WebName);
  }
  [Fact]
  public async Task Utf8_inventory_names_ignore_the_parent_console_code_page()
  {
    const string name="Fixture 🙂 e\u0301 device";
    var code="import sys;sys.stdout.buffer.write('Fixture \\U0001f642 e\\u0301 device'.encode('utf-8'))";
    var start=AndroidDeviceList.Command(TestPython.Executable,["-c",code]);
    var previous=Console.OutputEncoding;Process process;
    try{Console.OutputEncoding=Encoding.Latin1;process=Process.Start(start)??throw new IOException("The own inventory probe did not start.");}
    finally{Console.OutputEncoding=previous;}
    using(process){var output=await process.StandardOutput.ReadToEndAsync();await process.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(5));Assert.Equal(0,process.ExitCode);Assert.Equal(name,output);}
  }
}
