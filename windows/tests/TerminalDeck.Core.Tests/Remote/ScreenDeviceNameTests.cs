using System.Globalization;
using TerminalDeck.Core.Remote;

namespace TerminalDeck.Core.Tests.Remote;

public sealed class ScreenDeviceNameTests
{
  [Fact]
  public void Unequal_digit_widths_do_not_hide_the_only_distinguishing_number()
  {
    var names=Enumerable.Range(1,4).Select(i=>"Combined very long shared device name "+i+" unique suffix").ToArray();
    static double Measure(string text)=>text.Sum(c=>c=='1'?.35:1d);
    for(var available=16d;available<30;available+=.25)
      for(int i=0;i<names.Length;i++)
        Assert.Contains((i+1).ToString(CultureInfo.InvariantCulture),ScreenDeviceName.Fit(names[i],available,Measure,names));
  }
  [Fact]
  public void Colliding_fits_keep_the_number_before_a_shared_ending()
  {
    var names=Enumerable.Range(1,4).Select(i=>"Combined very long shared device name 🙂 e\u0301 "+i+" unique suffix").ToArray();
    var shown=names.Select(n=>ScreenDeviceName.Fit(n,20,Width,names)).ToArray();
    Assert.Equal(4,shown.Distinct().Count());
    for(int i=0;i<shown.Length;i++){Assert.Contains((i+1).ToString(CultureInfo.InvariantCulture),shown[i]);Assert.True(Width(shown[i])<=20);}
  }
  private static double Width(string text) => StringInfo.ParseCombiningCharacters(text).Length;

  [Fact]
  public void Long_names_keep_both_ends_and_distinguish_four_devices()
  {
    var shown = Enumerable.Range(1, 4).Select(i => ScreenDeviceName.Fit("A very long Android device " + i, 13, Width)).ToArray();
    Assert.Equal(4, shown.Distinct().Count());
    for (var i = 0; i < shown.Length; i++)
    {
      Assert.StartsWith("A very", shown[i]); Assert.Contains("…", shown[i]);
      Assert.EndsWith((i + 1).ToString(CultureInfo.InvariantCulture), shown[i]); Assert.True(Width(shown[i]) <= 13);
    }
  }

  [Fact]
  public void A_resize_uses_the_measured_width_and_restores_the_full_name()
  {
    const string name = "Device WW iii one";
    static double Measure(string text) => text.Sum(character => character == 'W' ? 3 : 1);
    var narrow = ScreenDeviceName.Fit(name, 9, Measure);
    var wider = ScreenDeviceName.Fit(name, 15, Measure);
    Assert.True(Measure(narrow) <= 9); Assert.True(Measure(wider) <= 15);
    Assert.True(narrow.Length < wider.Length);
    Assert.Equal(name, ScreenDeviceName.Fit(name, 30, Measure));
  }

  [Fact]
  public void Combining_marks_and_emoji_are_never_split()
  {
    var shown = ScreenDeviceName.Fit("A\u0301🙂🙂phone🙂Z\u0301", 5, Width);
    Assert.Equal("A\u0301🙂…🙂Z\u0301", shown);
  }

  [Theory]
  [InlineData(0, "")]
  [InlineData(0.5, "")]
  [InlineData(1, "…")]
  public void Very_narrow_names_still_fit(double available, string expected) => Assert.Equal(expected, ScreenDeviceName.Fit("Device", available, Width));
}
