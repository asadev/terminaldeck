using System.Runtime.InteropServices;
using System.ComponentModel;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.Graphics;

namespace TerminalDeck.App.Views;

// Retain the original WinUI control and its normal composition/input host.
// Only an unavailable window lends that control to a non-activating root.
internal sealed class BrowserPaintHost : IAsyncDisposable
{
  private readonly WebView2 view;
  private readonly Panel originalParent;
  private readonly XamlRoot originalRoot;
  private readonly Window window;
  private readonly Grid content;
  private bool detached;
  internal static bool LastHostStayedOffscreen { get; private set; }
  internal static nint CurrentForegroundWindow => GetForegroundWindow();

  private BrowserPaintHost(WebView2 view, double width, double height)
  {
    this.view = view;
    originalParent = view.Parent as Panel ?? throw new InvalidOperationException("The original browser page has no retained parent.");
    originalRoot = view.XamlRoot;
    window = new();
    content = new Grid { Width = width, Height = height, Opacity = 0, IsHitTestVisible = false, RequestedTheme = view.ActualTheme };
    window.Content = content; window.AppWindow.IsShownInSwitchers = false;
    var presenter = OverlappedPresenter.Create(); presenter.SetBorderAndTitleBar(false, false);
    presenter.IsResizable = false; presenter.IsMinimizable = false; presenter.IsMaximizable = false;
    window.AppWindow.SetPresenter(presenter);
    var handle = WinRT.Interop.WindowNative.GetWindowHandle(window);
    Marshal.SetLastPInvokeError(0);
    var previous = SetWindowLongPtrW(handle, -20, GetWindowLongPtrW(handle, -20) | 0x08000080);
    if (previous == 0 && Marshal.GetLastPInvokeError() != 0) { window.Close(); throw new Win32Exception(Marshal.GetLastPInvokeError(), "The browser rendering host could not refuse activation."); }
    var size = new SizeInt32((int)Math.Ceiling(width * originalRoot.RasterizationScale), (int)Math.Ceiling(height * originalRoot.RasterizationScale));
    var x = GetSystemMetrics(76) - size.Width - 32; var y = GetSystemMetrics(77) - size.Height - 32;
    window.AppWindow.MoveAndResize(new RectInt32(x, y, size.Width, size.Height));
    LastHostStayedOffscreen = GetWindowRect(handle, out var rect) && rect.Right <= GetSystemMetrics(76) && rect.Bottom <= GetSystemMetrics(77);
    if (!LastHostStayedOffscreen) { window.Close(); throw new InvalidOperationException("The browser rendering host could not stay outside the desktop."); }
  }

  internal static async Task<BrowserPaintHost?> BeginAsync(WebView2 view, double width, double height)
  {
    var root = view.XamlRoot; var app = AppWindow.GetFromWindowId(root.ContentIslandEnvironment.AppWindowId);
    if (root.IsHostVisible && app.IsVisible && app.Presenter is not OverlappedPresenter { State: OverlappedPresenterState.Minimized }) return null;
    var originalCore = view.CoreWebView2;
    var host = new BrowserPaintHost(view, width, height);
    try
    {
      await LoadedAsync(host.content, () => host.window.AppWindow.Show(false));
      if (!host.VerifyOffscreen()) throw new InvalidOperationException("The browser rendering host moved onto the desktop.");
      view.IsTabStop = false;
      view.GettingFocus += host.RefuseFocus;
      host.detached = true; await DetachAsync(view, host.originalParent);
      // Complete the public detach before adopting into another root. A
      // synchronous remove/add races the delayed Unloaded notification.
      await LoadedAsync(view, () => host.content.Children.Add(view));
      if (!ReferenceEquals(originalCore, view.CoreWebView2)) throw new InvalidOperationException("The original browser controller changed during rendering-host adoption.");
      return host;
    }
    catch { await host.DisposeAsync(); throw; }
  }

  private void RefuseFocus(UIElement sender, GettingFocusEventArgs args) => args.TryCancel();
  private bool VerifyOffscreen()
  {
    var handle = WinRT.Interop.WindowNative.GetWindowHandle(window);
    var offscreen = GetWindowRect(handle, out var rect) && rect.Right <= GetSystemMetrics(76) && rect.Bottom <= GetSystemMetrics(77);
    LastHostStayedOffscreen &= offscreen;
    return offscreen;
  }

  private static async Task LoadedAsync(FrameworkElement element, Action attach)
  {
    var ready = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    void Loaded(object sender, RoutedEventArgs args) => ready.TrySetResult();
    element.Loaded += Loaded;
    try { attach(); if (!element.IsLoaded) await ready.Task.WaitAsync(TimeSpan.FromSeconds(5)); }
    finally { element.Loaded -= Loaded; }
  }
  private static async Task DetachAsync(FrameworkElement element, Panel parent)
  {
    var gone = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    void Unloaded(object sender, RoutedEventArgs args) => gone.TrySetResult();
    element.Unloaded += Unloaded;
    try { parent.Children.Remove(element); if (element.IsLoaded) await gone.Task.WaitAsync(TimeSpan.FromSeconds(5)); }
    finally { element.Unloaded -= Unloaded; }
  }
  public async ValueTask DisposeAsync()
  {
    try
    {
      if (detached)
      {
        if (ReferenceEquals(view.Parent, content)) await DetachAsync(view, content);
        if (view.Parent is null && view.CoreWebView2 is not null)
        {
          await LoadedAsync(view, () => originalParent.Children.Add(view));
        }
        if (ReferenceEquals(view.Parent, originalParent))
        {
          if (!ReferenceEquals(view.XamlRoot, originalRoot)) throw new InvalidOperationException("The original browser root could not be restored.");
          view.IsTabStop = originalParent.IsHitTestVisible && originalParent.Opacity > 0 && originalRoot.IsHostVisible;
        }
      }
    }
    finally { view.GettingFocus -= RefuseFocus; VerifyOffscreen(); window.Close(); }
  }

  [StructLayout(LayoutKind.Sequential)] private struct NativeRect { public int Left, Top, Right, Bottom; }
  [DllImport("user32.dll")] private static extern nint GetForegroundWindow();
  [DllImport("user32.dll")] private static extern int GetSystemMetrics(int index);
  [DllImport("user32.dll", SetLastError = true)] private static extern nint GetWindowLongPtrW(nint window, int index);
  [DllImport("user32.dll", SetLastError = true)] private static extern nint SetWindowLongPtrW(nint window, int index, nint value);
  [DllImport("user32.dll")]
  [return: MarshalAs(UnmanagedType.Bool)] private static extern bool GetWindowRect(nint window, out NativeRect rect);
}
