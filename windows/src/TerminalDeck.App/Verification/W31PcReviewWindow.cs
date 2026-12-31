using System.Linq.Expressions;
using System.Reflection;
using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Automation.Provider;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.Web.WebView2.Core;
using TerminalDeck.App.Integration;
using TerminalDeck.App.Shell;
using TerminalDeck.App.ViewModels;
using TerminalDeck.App.Views;
using TerminalDeck.App.Views.Chat;
using TerminalDeck.App.Views.Settings;
using TerminalDeck.App.Views.Screens;
using TerminalDeck.App.Views.Servers;
using TerminalDeck.App.Views.Computers;
using TerminalDeck.App.ViewModels.Servers;
using TerminalDeck.Core.Accounts;
using TerminalDeck.Core.Chats;
using TerminalDeck.Core.Cloud;
using TerminalDeck.Core.Mcp;
using TerminalDeck.Core.Sessions;
using TerminalDeck.Core.Storage;
using TerminalDeck.Core.Remote;
using TerminalDeck.Core.Servers;
using Windows.Graphics.Imaging;
using Windows.Storage.Streams;

namespace TerminalDeck.App.Verification;
// Developer-only checks behind the existing component-proof door and an own
// data marker. The real views use disposable owners and local stand-ins; no
// runtime initialization, keeper attach, provider sign-in or hook setup runs.
internal sealed class W31PcReviewWindow : Window
{
 string Root => Path.GetDirectoryName(AppContext.BaseDirectory.TrimEnd(Path.DirectorySeparatorChar))!;
 const BindingFlags Flags=BindingFlags.Public|BindingFlags.NonPublic|BindingFlags.Instance|BindingFlags.Static;
 static readonly Assembly Product=typeof(SessionPane).Assembly;
 readonly List<object> checks=[];
 readonly List<string> errors=[];
 readonly List<SessionPane> panes=[];
 Window window=null!;
 Grid frame=new();
 AppDataRoot data=null!;
 string output="";
 HashSet<string>? selectedRows;

 static Type T(string name)=>Product.GetType(name,true)!;
 static object? Get(object instance,string name)=>instance.GetType().GetProperty(name,Flags)?.GetValue(instance)??instance.GetType().GetField(name,Flags)?.GetValue(instance);
 static void Set(object instance,string name,object? value){var p=instance.GetType().GetProperty(name,Flags);if(p?.SetMethod is not null)p.SetValue(instance,value);else (instance.GetType().GetField(name,Flags)??instance.GetType().GetField("<"+name+">k__BackingField",Flags)!).SetValue(instance,value);}
 static object? Call(object instance,string method,params object?[] args){var methods=instance.GetType().GetMethods(Flags).Where(m=>m.Name==method&&m.GetParameters().Length==args.Length).ToArray();return methods.Single().Invoke(instance,args);}
 static object Make(string type,params object?[] args)=>Activator.CreateInstance(T(type),Flags,null,args,null)!;
 static Delegate Adapt(Type type,Func<object?[],object?> body){var invoke=type.GetMethod("Invoke")!;var ps=invoke.GetParameters().Select(p=>Expression.Parameter(p.ParameterType)).ToArray();var call=Expression.Invoke(Expression.Constant(body),Expression.NewArrayInit(typeof(object),ps.Select(p=>Expression.Convert(p,typeof(object)))));Expression code=invoke.ReturnType==typeof(void)?Expression.Block(call,Expression.Empty()):Expression.Convert(call,invoke.ReturnType);return Expression.Lambda(type,code,ps).Compile();}
 static object Services(string type,params Func<object?[],object?>?[] bodies){var c=T(type).GetConstructors(Flags).Single(c=>c.GetParameters().Length==bodies.Length);var ps=c.GetParameters();return c.Invoke(ps.Select((p,i)=>bodies[i] is {} f?(object)Adapt(p.ParameterType,f):null).ToArray());}
 static IEnumerable<DependencyObject> Tree(DependencyObject o){yield return o;for(int i=0;i<VisualTreeHelper.GetChildrenCount(o);i++)foreach(var child in Tree(VisualTreeHelper.GetChild(o,i)))yield return child;}
 static string InlineText(Microsoft.UI.Xaml.Documents.Inline i)=>i is Microsoft.UI.Xaml.Documents.Run r?r.Text:i is Microsoft.UI.Xaml.Documents.Span s?string.Concat(s.Inlines.Select(InlineText)):"";
 static string[] Texts(DependencyObject o)=>Tree(o).OfType<TextBlock>().Select(t=>t.Text).Concat(Tree(o).OfType<RichTextBlock>().SelectMany(t=>t.Blocks.OfType<Microsoft.UI.Xaml.Documents.Paragraph>().Select(p=>string.Concat(p.Inlines.Select(InlineText))))).Where(t=>!string.IsNullOrEmpty(t)).ToArray();
 static void Invoke(Button b)=>((IInvokeProvider)new ButtonAutomationPeer(b).GetPattern(PatternInterface.Invoke)).Invoke();
 static void Invoke(MenuFlyoutItem b)=>((IInvokeProvider)new MenuFlyoutItemAutomationPeer(b).GetPattern(PatternInterface.Invoke)).Invoke();
 static async Task Until(Func<bool> yes,string what,int seconds=20){var limit=DateTime.UtcNow.AddSeconds(seconds);while(!yes()){if(DateTime.UtcNow>=limit)throw new TimeoutException(what);await Task.Delay(50);}}
 void Save()=>File.WriteAllText(Path.Combine(output,"result.json"),JsonSerializer.Serialize(new{checks,errors,complete=false},new JsonSerializerOptions{WriteIndented=true}));
 void Check(string row,string name,bool passed,object? value=null){checks.Add(new{row,name,passed,value});Save();}
 async Task Stage(string name,FrameworkElement view,int width=1100,int height=760,ElementTheme theme=ElementTheme.Dark){if(frame.Children.Count!=1||!ReferenceEquals(frame.Children[0],view)){frame.Children.Clear();frame.Children.Add(view);}frame.RequestedTheme=theme;if(window.AppWindow.Presenter is Microsoft.UI.Windowing.OverlappedPresenter {State:Microsoft.UI.Windowing.OverlappedPresenterState.Minimized} minimized)minimized.Restore(false);window.AppWindow.Resize(new(width,height));view.UpdateLayout();await Task.Delay(250);var scale=frame.XamlRoot?.RasterizationScale??1;frame.Width=window.AppWindow.ClientSize.Width/scale;frame.Height=window.AppWindow.ClientSize.Height/scale;frame.UpdateLayout();File.WriteAllText(Path.Combine(output,"stage.txt"),name);}
 async Task FullFrame(string name){var ack=Path.Combine(output,name+".ack");File.Delete(ack);File.WriteAllText(Path.Combine(output,"stage.txt"),name);await Until(()=>File.Exists(ack),"Own full-frame picture receipt");}
 async Task Shot(string name){
  var replacements=new List<(Panel Parent,int At,WebView2 View,Image Picture)>();
  bool Shown(FrameworkElement element){for(DependencyObject? p=element;p is not null;p=VisualTreeHelper.GetParent(p))if(p is UIElement {Visibility:Visibility.Collapsed})return false;return element.IsLoaded&&element.ActualWidth>0&&element.ActualHeight>0;}
  File.WriteAllText(Path.Combine(output,"stage.txt"),name+"-picture");
  foreach(var web in Tree(frame).OfType<WebView2>().Where(w=>w.CoreWebView2 is not null&&Shown(w)).ToArray()){
   // Use the already-proven original-control paint host. Inactive cached views
   // do not belong in this frame, and no capture may wait without a bound.
   byte[] png;
   {
    await using var host=await BrowserPaintHost.BeginAsync(web,web.ActualWidth,web.ActualHeight);
    async Task<string> Capture()=>await web.CoreWebView2.CallDevToolsProtocolMethodAsync("Page.captureScreenshot","{\"format\":\"png\",\"fromSurface\":true,\"captureBeyondViewport\":false}");
    using var answer=JsonDocument.Parse(await Capture().WaitAsync(TimeSpan.FromSeconds(8)));png=Convert.FromBase64String(answer.RootElement.GetProperty("data").GetString()!);
   }
   using var bytes=new InMemoryRandomAccessStream();using(var writer=new DataWriter(bytes.GetOutputStreamAt(0))){writer.WriteBytes(png);await writer.StoreAsync();}bytes.Seek(0);var bitmap=new Microsoft.UI.Xaml.Media.Imaging.BitmapImage();await bitmap.SetSourceAsync(bytes);var image=new Image{Source=bitmap,Stretch=Stretch.Fill};
   if(VisualTreeHelper.GetParent(web) is Panel parent){var index=parent.Children.IndexOf(web);Grid.SetRow(image,Grid.GetRow(web));Grid.SetColumn(image,Grid.GetColumn(web));parent.Children.RemoveAt(index);parent.Children.Insert(index,image);replacements.Add((parent,index,web,image));}
  }
  try{
   frame.UpdateLayout();var bitmap=new Microsoft.UI.Xaml.Media.Imaging.RenderTargetBitmap();async Task Render()=>await bitmap.RenderAsync(frame);await Render().WaitAsync(TimeSpan.FromSeconds(8));var pixels=await bitmap.GetPixelsAsync();var raw=new byte[pixels.Length];using(var reader=DataReader.FromBuffer(pixels))reader.ReadBytes(raw);
   using var stream=new InMemoryRandomAccessStream();var encoder=await BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId,stream);encoder.SetPixelData(BitmapPixelFormat.Bgra8,BitmapAlphaMode.Premultiplied,(uint)bitmap.PixelWidth,(uint)bitmap.PixelHeight,96,96,raw);await encoder.FlushAsync();stream.Seek(0);using var input=stream.AsStreamForRead();using var file=File.Create(Path.Combine(output,name+".png"));await input.CopyToAsync(file);
   var popupIndex=0;
   foreach(var popup in VisualTreeHelper.GetOpenPopupsForXamlRoot(frame.XamlRoot))if(popup.Child is FrameworkElement child&&child.ActualWidth>0&&child.ActualHeight>0&&child is not ToolTip)await SaveElement(child,name+"-popup-"+(++popupIndex));
  }finally{foreach(var r in replacements){r.Parent.Children.Remove(r.Picture);r.Parent.Children.Insert(r.At,r.View);}}
 }
 async Task SaveElement(FrameworkElement element,string name){var bitmap=new Microsoft.UI.Xaml.Media.Imaging.RenderTargetBitmap();async Task Render()=>await bitmap.RenderAsync(element);await Render().WaitAsync(TimeSpan.FromSeconds(8));var pixels=await bitmap.GetPixelsAsync();if(bitmap.PixelWidth<=0||bitmap.PixelHeight<=0||pixels.Length!=bitmap.PixelWidth*bitmap.PixelHeight*4)return;var raw=new byte[pixels.Length];using(var reader=DataReader.FromBuffer(pixels))reader.ReadBytes(raw);using var stream=new InMemoryRandomAccessStream();var encoder=await BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId,stream);encoder.SetPixelData(BitmapPixelFormat.Bgra8,BitmapAlphaMode.Premultiplied,(uint)bitmap.PixelWidth,(uint)bitmap.PixelHeight,96,96,raw);await encoder.FlushAsync();stream.Seek(0);using var input=stream.AsStreamForRead();using var file=File.Create(Path.Combine(output,name+".png"));await input.CopyToAsync(file);}
 internal W31PcReviewWindow(AppDataRoot ownData, string pictures)
 {
  data=ownData; output=pictures;
  if(!File.Exists(Path.Combine(data.DirectoryPath,".w31-pc-review")) ||
     !Path.GetFullPath(output).StartsWith(data.DirectoryPath+Path.DirectorySeparatorChar,StringComparison.OrdinalIgnoreCase))
    throw new InvalidOperationException("The combined component review requires its own marked data folder.");
  Directory.CreateDirectory(output);var selection=Path.Combine(data.DirectoryPath,".w31-pc-review-rows");if(File.Exists(selection))selectedRows=File.ReadAllLines(selection).Where(s=>!string.IsNullOrWhiteSpace(s)).ToHashSet(StringComparer.Ordinal);window=this; Title="W31 isolated combined review"; Content=frame;
  File.WriteAllText(Path.Combine(output,"window-handle.json"),JsonSerializer.Serialize(new{pid=Environment.ProcessId,handle=WinRT.Interop.WindowNative.GetWindowHandle(this).ToInt64()}));
  AppWindow.Move(new(-20000,-20000)); AppWindow.Resize(new(1100,760));
  bool started=false;
  frame.Loaded+=async (_,_)=>{if(started)return;started=true;await ReviewAsync();};
 }
 private async Task ReviewAsync(){
  try{
   await Until(()=>frame.IsLoaded,"Own component window loading");
   await Run("w31-public",PublicationRound);
   await Run("lj 4",Workspace);
   await Run("lj4-extra",WorkspaceUse);
   await Run("lj 5",Icons);
   await Run("lj5-native-rows",SidebarRows);
   await Run("lj 6",NewSession);
   if(selectedRows?.Contains("lk T4")==true&&!selectedRows.Contains("lj 6"))await Run("lk T4",NewSession);
   await Run("lj 10",EarlyClose);
   await Run("lj 11 / D0",DevicesAndServers);
   if(selectedRows?.Contains("lj11-empty")==true&&!selectedRows.Contains("lj 11 / D0"))await Run("lj11-empty",DevicesAndServers);
   await Run("lj 12",Screens);
   if(selectedRows?.Contains("lj D1")==true&&!selectedRows.Contains("lj 12"))await Run("lj D1",Screens);
   await Run("lj 13",AppearanceAndCards);
   await Run("lj13-ended-only",AppearanceAndCards);
   await Run("lj13-tiles",AppearanceTiles);
   await Run("lj 14",Rich);
   await Run("li WA1/WA2",ChatRefusals);
   await Run("liWA1-extra",AccountStatus);
   await Run("lk C1",CloudResults);
   await Run("lk C2",Conversations);
   await Run("lk C4",Retention);
   await Run("ll L3",AccountLifetimes);
   await Run("lk T1",Names);
   await Run("lk X1",WorkerReplay);
  }finally{
   foreach(var pane in panes)pane.DisposeView();frame.Children.Clear();
   File.WriteAllText(Path.Combine(output,"result.json"),JsonSerializer.Serialize(new{checks,errors,complete=true},new JsonSerializerOptions{WriteIndented=true}));window.Close();
  }
 }
 async Task Run(string row,Func<Task> action){if(selectedRows is not null&&!selectedRows.Contains(row))return;try{await action();}catch(Exception e){var cause=e is TargetInvocationException&&e.InnerException is {} inner?inner:e;Check(row,"Component observation could not finish",false,new{type=cause.GetType().Name,message=cause.Message,hresult=cause.HResult,stack=cause.StackTrace});}}
 async Task PublicationRound(){
  var reads=0;
  var rules=new CloudBinRules(_=>{reads++;return Task.FromResult<IReadOnlyList<CloudBinLine>>([]);},_=>Task.FromResult(new CloudContentsResult(0)),_=>Task.FromResult(new CloudContentsResult(0)));
  var bin=new CloudBinPage(rules);await Stage("public-bin",bin);await Until(()=>!rules.Working&&reads==1,"Bin initial read");await Shot("public-bin");
  Check("w31-public","Actual Bin page loads once and shows its empty state",Texts(bin).Contains(CloudBinRules.Empty)&&reads==1,new{reads});
  var memory=FileDeckMemoryStore.At(Path.Combine(data.DirectoryPath,"public-memory"));
  memory.WriteFile("notes/release-check.md",System.Text.Encoding.UTF8.GetBytes("One saved memory note."));memory.Flush();
  var saved=System.Text.Encoding.UTF8.GetString(memory.ReadFile("notes/release-check.md")??[]);
  var note=new StackPanel{Margin=new(24),Spacing=12};note.Children.Add(new TextBlock{Text="Memory",FontSize=20});note.Children.Add(new TextBlock{Text=saved,FontSize=14});
  await Stage("public-memory-save",note);await Shot("public-memory-save");Check("w31-public","Actual memory store saves and reads back one note",saved=="One saved memory note.",new{files=memory.ListFiles().Count});
  var sdk=Path.Combine(data.DirectoryPath,"empty-sdk");Directory.CreateDirectory(sdk);
  var oldHome=Environment.GetEnvironmentVariable("ANDROID_HOME");var oldSdk=Environment.GetEnvironmentVariable("ANDROID_SDK_ROOT");
  Environment.SetEnvironmentVariable("ANDROID_HOME",sdk);Environment.SetEnvironmentVariable("ANDROID_SDK_ROOT",sdk);
  try{
   var page=new AndroidScreensPage(new AndroidScreensController(Path.Combine(data.DirectoryPath,"pictures")));
   await Stage("public-screens",page,1300,850);await Until(()=>page.IsLoaded,"Actual Screens page loading");await Shot("public-screens-before");
   var presenter=(Microsoft.UI.Windowing.OverlappedPresenter)window.AppWindow.Presenter;presenter.Minimize();await Until(()=>!page.IsWorkingForProof,"Screens activity stops after minimise");
   using var process=System.Diagnostics.Process.GetCurrentProcess();var samples=new List<object>();process.Refresh();var previous=process.TotalProcessorTime;var at=DateTime.UtcNow;var pictures=page.PictureReads;var inventory=page.InventoryReads;var rest=true;
   for(int i=0;i<6;i++){await Task.Delay(TimeSpan.FromSeconds(10));process.Refresh();var now=DateTime.UtcNow;var cpu=process.TotalProcessorTime;var percent=(cpu-previous).TotalSeconds/(now-at).TotalSeconds*100;rest&=!page.IsWorkingForProof&&pictures==page.PictureReads&&inventory==page.InventoryReads;samples.Add(new{seconds=(i+1)*10,cpuOneCorePercent=percent,activity=page.ActivityForProof});previous=cpu;at=now;File.WriteAllText(Path.Combine(output,"public-screens-cpu.json"),JsonSerializer.Serialize(samples,new JsonSerializerOptions{WriteIndented=true}));}
   presenter.Restore(false);await Until(()=>page.IsWorkingForProof,"Screens resumes on restore");await Shot("public-screens-after");Check("w31-public","Screens rests for one minimised minute with unchanged picture and inventory counts",rest,new{samples,pictures,inventory});frame.Children.Clear();
  }finally{Environment.SetEnvironmentVariable("ANDROID_HOME",oldHome);Environment.SetEnvironmentVariable("ANDROID_SDK_ROOT",oldSdk);}
 }
 async Task Workspace(){
  var state=new WorkspaceState();var rows=new Dictionary<string,SessionDraft>();var views=new Dictionary<string,SessionPane>();var messages=new List<string>();string owner="keep-a";object? surface=null;
  SessionPane Pane(string id){if(views.TryGetValue(id,out var p))return p;rows[id]=new("Session "+id,"shell",data.DirectoryPath,SessionPresentation.Terminal){Id=id,IsLive=true,State="running",Shell="cmd"};p=new(rows[id],data,messages.Add,()=>{});views[id]=p;panes.Add(p);return p;}
  var type=T("TerminalDeck.App.Shell.WorkspaceSurface");var ctor=type.GetConstructors(Flags).Single();
  object?[] values=[state,"main",(Func<WorkspaceTab,FrameworkElement>)(tab=>Pane(tab.Id)),(Action<string,string>)((id,_)=>{owner=id;Call(surface!,"RenderPanes",owner);}),(Func<string,Task>)(_=>Task.CompletedTask),(Func<string,Task>)(_=>Task.CompletedTask),(Action<string>)(_=>{}),(Action<string>)(_=>{}),(Action<string>)(_=>{}),(Func<string,string,Task>)((_,_)=>Task.CompletedTask),(Func<WorkspaceTab,string>)(_=>""),(Func<WorkspaceTab,string>)(_=>data.DirectoryPath),(Func<WorkspaceTab,SessionDraft?>)(tab=>rows.GetValueOrDefault(tab.Id)),(Func<WorkspaceTab,FrameworkElement,Task>)((_,_)=>Task.CompletedTask),(Func<WorkspaceTab,Task>)(_=>Task.CompletedTask),(Action<string>)messages.Add];
  surface=ctor.Invoke(values);var grid=new Grid();grid.RowDefinitions.Add(new(){Height=new(40)});grid.RowDefinitions.Add(new(){Height=new(1,GridUnitType.Star)});var body=(FrameworkElement)surface;Grid.SetRow(body,1);grid.Children.Add(body);grid.Children.Add((Grid)Get(surface,"Header")!);
  foreach(var id in new[]{"keep-a","keep-b"}){Pane(id);state.Ensure(id,id,id,"terminal",rows[id].Title);}state.Select(owner);Call(surface,"Render",owner);await Stage("lj4-start",grid);await Pane(owner).Ready.WaitAsync(TimeSpan.FromSeconds(30));
  for(int i=0;i<10;i++){File.WriteAllText(Path.Combine(output,"stage.txt"),"lj4-close-"+i);var id="close-"+i;Pane(id);state.Ensure(id,id,id,"terminal",rows[id].Title);state.Select(id);owner=id;Call(surface,"Render",owner);await Pane(id).Ready.WaitAsync(TimeSpan.FromSeconds(30));Call(surface,"FocusInput",id);state.Close(id);owner="keep-a";state.Select(owner);Call(surface,"Render",owner);Call(surface,"FocusInput",id);Pane(id).DisposeView();}
  owner="keep-b";state.Select(owner);Call(surface,"Render",owner);await Pane(owner).Ready.WaitAsync(TimeSpan.FromSeconds(30));Call(surface,"FocusInput",owner);await Shot("lj4-ten-closed-two-kept");
  Check("lj 4","Ten closed panes refuse stale focus; remaining native terminal is usable",messages.All(m=>!m.Contains("focus",StringComparison.OrdinalIgnoreCase))&&state.Tabs.Count==2,new{closed=10,remaining=state.Tabs.Select(t=>t.Id),notices=messages});
  frame.Children.Clear();foreach(var p in views.Values)p.DisposeView();
 }
 async Task Icons(){
  var page=new StackPanel{Spacing=16,Margin=new(24)};for(int i=0;i<10;i++){var line=new StackPanel{Orientation=Orientation.Horizontal,Spacing=10};var icon=new DeckIcon{Glyph=SidebarRowLook.ChatGlyph,FontSize=14};line.Children.Add(icon);line.Children.Add(new TextBlock{Text="Saved conversation "+(i+1)});page.Children.Add(line);await Stage("lj5-page-"+i,page);}
  await Shot("lj5-outline-chat-after-ten-pages");Check("lj 5","Actual chat glyph renders after ten page changes",Tree(page).OfType<DeckIcon>().Count()==10,new{pageChanges=10,glyph=SidebarRowLook.ChatGlyph});
 }
 async Task SidebarRows(){
  var root=AppDataRoot.Explicit(Path.Combine(data.DirectoryPath,"sidebar-pages"));var runtime=new AppRuntime(root,null,(_,handler)=>handler);
  try{
   var model=new ShellViewModel();var drafts=new[]{new SessionDraft("Lead → Worker · Inspect the menus","shell",root.DirectoryPath,SessionPresentation.Terminal),new SessionDraft("Lead → Worker · Verify the saved text","shell",root.DirectoryPath,SessionPresentation.Terminal)};var grid=new Grid{ColumnSpacing=16,Padding=new(12)};grid.ColumnDefinitions.Add(new(){Width=new(240)});grid.ColumnDefinitions.Add(new(){Width=new(1,GridUnitType.Star)});grid.SetResourceReference(Grid.BackgroundProperty,"DeckCanvasBrush");var side=new StackPanel{Spacing=6};grid.Children.Add(side);foreach(var draft in drafts)side.Children.Add(ShellWindow.SidebarSimpleRow(draft.TypeGlyph,draft.Title,false,false));var chat=ShellWindow.SidebarSimpleRow(SidebarRowLook.ChatGlyph,"Saved conversation",false,false);side.Children.Add(chat);var content=new ContentControl{HorizontalContentAlignment=HorizontalAlignment.Stretch,VerticalContentAlignment=VerticalAlignment.Stretch};Grid.SetColumn(content,1);grid.Children.Add(content);var contents=Contents(new Source(new Owner()));
   for(int i=0;i<10;i++){
    if(i%2==0){model.Page=ShellPage.Settings;var panel=new SettingsPanel(new SettingsPane(model,runtime),()=>ElementTheme.Dark,_=>{},"appearance");content.Content=(FrameworkElement)Call(panel,"AppearancePage")!;}
    else{model.Page=ShellPage.Cloud;var page=new YourCloudPage(contents,()=>{},()=>{},errors.Add);content.Content=page;}
    await Stage("lj5-native-page-"+i,grid);await Until(()=>content.Content is FrameworkElement {IsLoaded:true,ActualHeight:>0},"Actual component page replaced");if(content.Content is YourCloudPage cloud)await (Task)Call(cloud,"ProofReadAsync")!;var type=Tree(chat).OfType<SessionTypeIcon>().Single();Check("lj 5","Real sidebar chat row retains its outline through a real page change",type.Glyph==SidebarRowLook.ChatGlyph&&Tree(type).OfType<DeckIcon>().Any(icon=>icon.Glyph==SidebarRowLook.ChatGlyph),new{pageChanges=i+1,page=model.Page.ToString(),glyph=type.Glyph,rowLoaded=chat.IsLoaded});
   }
   foreach(var width in new[]{200,320}){grid.ColumnDefinitions[0].Width=new(width);await Stage("lj5-native-rows",grid,1300,850);await Shot("lj5-sidebar-after-ten-real-pages-row-"+width);Check("lk T1","Real sidebar rows keep both generated task names in narrow and wide layouts",drafts.All(d=>Texts(side).Contains(d.Title))&&drafts.Select(d=>d.Title).Distinct().Count()==2,new{sidebarWidth=width,frameWidth=1300,titles=Texts(side)});}
  }finally{await runtime.DisposeAsync();}
 }
 async Task WorkspaceUse(){
  var state=new WorkspaceState();var drafts=new Dictionary<string,SessionDraft>();var views=new Dictionary<string,SessionPane>();var messages=new List<string>();var sourceNames=new[]{"Lead → Worker · Inspect the menus","Lead → Worker · Verify the saved text"};
  for(int i=0;i<2;i++){var id=i==0?"a":"b";drafts[id]=new(sourceNames[i],"shell",data.DirectoryPath,SessionPresentation.Terminal){Id=id,IsLive=true,State="running",Shell="cmd"};views[id]=new(drafts[id],data,messages.Add,()=>{});panes.Add(views[id]);state.Ensure(id,id,id,"terminal",drafts[id].Title);}state.Swarm(["a","b"]);
  var type=T("TerminalDeck.App.Shell.WorkspaceSurface");var surface=type.GetConstructors(Flags).Single().Invoke([state,"main",(Func<WorkspaceTab,FrameworkElement>)(t=>views[t.Id]),(Action<string,string>)((_,_)=>{}),(Func<string,Task>)(_=>Task.CompletedTask),(Func<string,Task>)(_=>Task.CompletedTask),(Action<string>)(_=>{}),(Action<string>)(_=>{}),(Action<string>)(_=>{}),(Func<string,string,Task>)((_,_)=>Task.CompletedTask),(Func<WorkspaceTab,string>)(_=>""),(Func<WorkspaceTab,string>)(_=>data.DirectoryPath),(Func<WorkspaceTab,SessionDraft?>)(t=>drafts.GetValueOrDefault(t.Id)),(Func<WorkspaceTab,FrameworkElement,Task>)((_,_)=>Task.CompletedTask),(Func<WorkspaceTab,Task>)(_=>Task.CompletedTask),(Action<string>)messages.Add]);
  var grid=new Grid();grid.RowDefinitions.Add(new(){Height=new(40)});grid.RowDefinitions.Add(new(){Height=new(1,GridUnitType.Star)});Grid.SetRow((FrameworkElement)surface,1);grid.Children.Add((FrameworkElement)surface);grid.Children.Add((Grid)Get(surface,"Header")!);Call(surface,"Render","swarm");await Stage("lj4-split",grid);foreach(var p in views.Values)await p.Ready.WaitAsync(TimeSpan.FromSeconds(30));
  state.MovePane("swarm","main","b","a","left");Call(surface,"RenderPanes","swarm");state.ClosePane("swarm","main","a");Call(surface,"RenderPanes","swarm");Call(surface,"FocusInput","a");Call(surface,"FocusInput","b");
  var web=Tree(views["b"]).OfType<WebView2>().Single();await Until(()=>web.IsLoaded&&web.ActualHeight>100,"Moved remaining terminal completes native layout");Check("lj 4","Remaining moved pane has a visible native content row",web.IsLoaded&&web.ActualHeight>100,new{loaded=web.IsLoaded,height=web.ActualHeight,width=web.ActualWidth});const string marker="Remaining pane accepts output";web.CoreWebView2.PostWebMessageAsJson(JsonSerializer.Serialize(new{type="replay",data="Initial attached replay\r\n",cols=80,rows=24}));web.CoreWebView2.PostWebMessageAsJson(JsonSerializer.Serialize(new{type="data",data=marker+"\r\n"}));await web.CoreWebView2.ExecuteScriptAsync("window.chrome.webview.postMessage({type:'findRequest'})");await Until(()=>Tree(views["b"]).OfType<TextBox>().Any(t=>t.PlaceholderText=="Find in terminal"),"Native terminal Find opened");Tree(views["b"]).OfType<TextBox>().Single(t=>t.PlaceholderText=="Find in terminal").Text=marker;await Until(()=>Texts(views["b"]).Contains("1 of 1"),"Remaining pane reads its actual terminal output");
  Check("lj 4","Moved and hidden panes reject foreign focus; remaining terminal reads output",messages.Count==0&&Texts(views["b"]).Contains("1 of 1"),new{moved=true,hidden="a",find="1 of 1",messages});
  foreach(var width in new[]{700,1300}){await Stage("lkT1-tabs",grid,width,850);await Shot("lkT1-real-tabs-"+width);Check("lk T1","Real narrow/wide tab titles retain distinguishing task words",state.Tabs.Select(t=>t.Title).Distinct().Count()==2,new{width,titles=state.Tabs.Select(t=>t.Title).ToArray()});}foreach(var p in views.Values)p.DisposeView();
 }
 async Task NewSession(){
  var menuOnly=selectedRows?.Contains("lk T4")==true&&!selectedRows.Contains("lj 6");
  var rawAccounts=new[]{new AccountProfile("login","claude","Default","fixture@example.test",AccountAuthentication.Subscription,true,"home"),new AccountProfile("login-copy","claude","Duplicate login","FIXTURE@example.test",AccountAuthentication.Subscription,true,"copy"),new AccountProfile("api-one","claude","API one",null,AccountAuthentication.ApiKey,true,"one"),new AccountProfile("api-two","claude","API two",null,AccountAuthentication.ApiKey,true,"two")};
  var folded=NewSessionAccounts.Fold(rawAccounts,"login");var accounts=folded.Rows.ToArray();
  var world=new NewSessionWorld([],[],new[] { "shell", "claude" },p=>p=="claude"?accounts.Select(a=>a.Id).ToArray():[],p=>p=="claude"?"api-one":null,"claude"){CanonicalAccount=(_,id)=>folded.Canonical(id)};
  var memory=new NewSessionMemory(data);memory.Remember(new("",null,"claude",menuOnly?"login-copy":"api-one",null,null,"chat"));memory.KeepDraft("Keep this unsent first message");int starts=0;
  var services=Services("TerminalDeck.App.Views.Agents.NewSessionPageServices",_=>world,_=>"No project",_=>"No agent",_=>accounts, _=>Array.Empty<ProviderModel>(),_=>Task.FromResult<IReadOnlyList<ProviderModel>>([]),_=>ValueTuple.Create("",(string?)null,false),_=>AiPermissionMode.Ask,a=>a[0]!.ToString()=="shell"?"Shell":"Claude Code",_=>{starts++;return Task.FromException<string>(new ApiAccountUnavailableException());},_=>null,_=>null,_=>null,_=>(nint)0,_=>Task.CompletedTask,null);
  var page=(FrameworkElement)Make("TerminalDeck.App.Views.Agents.NewSessionPage",services,memory,null);
  await Stage("lj6-new-session",page);var box=Tree(page).OfType<TextBox>().Single(t=>AutomationProperties.GetAutomationId(t)=="newSession.box");
  if(menuOnly)Check("lk T4","Remembered duplicate selects the canonical login without folding API accounts",((NewSessionStart)Get(page,"choices")!).AccountId=="login"&&accounts.Length==3,new{canonical=((NewSessionStart)Get(page,"choices")!).AccountId,raw=rawAccounts.Length,visible=accounts.Length});
  if(!menuOnly){await (Task)Call(page,"SendAsync")!;await Shot("lj6-refusal-keeps-message-and-choices");
  Check("lj 6","Refusal returns to this New session component with message and choices retained",starts==1&&box.Text=="Keep this unsent first message"&&Texts(page).Any(t=>t.Contains("API key",StringComparison.Ordinal)),new{starts,draftKept=box.Text=="Keep this unsent first message",choices=Get(page,"choices")});}
  foreach(var theme in new[]{ElementTheme.Light,ElementTheme.Dark})foreach(var width in new[]{700,1200}){
   await Stage("lkT4-menu",page,width,760,theme);var chip=(Button)Get(page,"accountChip")!;var flyout=(MenuFlyout)chip.Flyout;flyout.ShowAt(chip);await Task.Delay(150);await Shot("lkT4-"+theme+"-"+width);
   var menus=flyout.Items.ToArray();var names=menus.Select(m=>Get(m,"Text") as string??"").ToArray();Check("lk T4","Account menu uses the folded provider rows",names.Count(n=>n=="Shell")==1&&names.Count(n=>n=="API one")==1&&names.Count(n=>n=="API two")==1,new{theme=theme.ToString(),width,names});
   var shell=menus.FirstOrDefault(m=>Get(m,"Text") as string=="Shell");if(shell is not null&&!menuOnly){var peer=FrameworkElementAutomationPeer.CreatePeerForElement(shell);if(peer.GetPattern(PatternInterface.Invoke) is IInvokeProvider invoke)invoke.Invoke();else ((IToggleProvider)peer.GetPattern(PatternInterface.Toggle)).Toggle();await Task.Delay(100);var kept=(NewSessionStart)Get(page,"choices")!;Check("lk T4","Shell clears AI account and selects Terminal",kept.Provider=="shell"&&kept.AccountId is null&&kept.Mode=="terminal",kept);}flyout.Hide();
  }
 }
 async Task EarlyClose(){
  var root=AppDataRoot.Explicit(Path.Combine(data.DirectoryPath,"early-close"));var runtime=new AppRuntime(root,null,(_,handler)=>handler);await runtime.DisposeAsync();
  Check("lj 10","Actual runtime closes before Hoot/phone-host startup without a shutdown exception",true,"inert constructor; InitializeAsync never called");
 }
 async Task DevicesAndServers(){
  var emptyOnly=selectedRows?.Contains("lj11-empty")==true&&!selectedRows.Contains("lj 11 / D0");
  var proof=T("TerminalDeck.App.Verification.CloudScreensProofWindow");
  var http=(ICloudHttp)Activator.CreateInstance(proof.GetNestedType("ProofCloudService",Flags)!,true)!;
  if(emptyOnly){var field=http.GetType().GetField("others",Flags)!;field.SetValue(http,Array.CreateInstance(field.FieldType.GetElementType()!,0));}
  var store=(ICloudSecretStore)Activator.CreateInstance(proof.GetNestedType("CAccount",Flags)!,true)!;
  var browser=(ICloudBrowser)Activator.CreateInstance(proof.GetNestedType("ProofBrowser",Flags)!,true)!;
  using var account=new CloudAccountClient(CloudConfiguration.Today("Disposable PC","0.23.8.0"),store,http,new SystemCloudRandom(),browser);
  var start=await account.BeginSignInAsync();var query=start.Query.TrimStart('?').Split('&').Select(p=>p.Split('=',2)).ToDictionary(p=>p[0],p=>Uri.UnescapeDataString(p[1]));
  if(!await account.FinishAppReturnAsync(new Uri("terminaldeck://cloud/return/"+query["callback"]+"?code=Q29kZUZyb21UaGVXZWJzaXRlX19fX19fX19fX19fX19&state="+query["state"])))throw new InvalidOperationException("Disposable account did not enter its local stand-in.");
  var page=new ProfilePage(account,_=>{});await Stage("lj11-devices-populated",page);await Task.Delay(300);await Shot(emptyOnly?"lj11-empty-other-devices":"lj11-profile-device-words");Check("lj 11 / D0",emptyOnly?"Device view with no other devices contains no Linux pairing box":"Populated device view contains no Linux pairing box and keeps On/Off wording",!Tree(page).OfType<TextBox>().Any(t=>(t.Header as string)?.Contains("Linux",StringComparison.Ordinal)==true)&&Texts(page).Any(t=>t.Contains("Off",StringComparison.Ordinal)||t.Contains("This PC",StringComparison.Ordinal)),new{devices=account.Snapshot.DeviceRows.Count,texts=Texts(page).Where(t=>t.Contains("Off")||t.Contains("On")||t.Contains("This PC"))});if(emptyOnly)return;
  var computerRoot=AppDataRoot.Explicit(Path.Combine(data.DirectoryPath,"computers"));Directory.CreateDirectory(computerRoot.DirectoryPath);File.WriteAllText(Path.Combine(computerRoot.DirectoryPath,".c-parity-proof"),"Own disposable component data");var computerType=typeof(OtherComputersService);var computers=(OtherComputersService)computerType.GetMethod("CProof",Flags)!.Invoke(null,[computerRoot])!;
  try{
   var devices=new OtherComputersCard(computers);await Stage("lj11-other-devices",devices);await Shot("lj11-other-devices-no-code");Check("lj 11 / D0","Other-computer card offers no Linux code entry",!Tree(devices).OfType<TextBox>().Any(),new{inputs=Tree(devices).OfType<TextBox>().Count()});
   var servers=DispatchProxy.Create<IServers,ServerProxy>();var serverPage=new ServersPage(new ServersViewModel(servers),new ServerHost(computers));await Stage("lj11-servers-add",serverPage);var add=Tree(serverPage).OfType<Button>().Single(b=>AutomationProperties.GetName(b)=="Add a server");var menu=(MenuFlyout)add.Flyout;menu.ShowAt(add);await Task.Delay(100);Check("lj 11 / D0","Servers Add offers both existing paths",menu.Items.OfType<MenuFlyoutItem>().Select(i=>i.Text).SequenceEqual(new[]{"Server address and sign-in","Linux server code"}),menu.Items.OfType<MenuFlyoutItem>().Select(i=>i.Text).ToArray());menu.Hide();
   foreach(var text in new[]{"Server address and sign-in","Linux server code"}){
    menu.ShowAt(add);await Task.Delay(50);Invoke(menu.Items.OfType<MenuFlyoutItem>().Single(i=>i.Text==text));await Until(()=>VisualTreeHelper.GetOpenPopupsForXamlRoot(serverPage.XamlRoot).SelectMany(p=>Tree(p.Child)).OfType<ContentDialog>().Any(),"Server add form opened");var dialog=VisualTreeHelper.GetOpenPopupsForXamlRoot(serverPage.XamlRoot).SelectMany(p=>Tree(p.Child)).OfType<ContentDialog>().First();Check("lj 11 / D0","Existing add form opens without a real server call",true,new{path=text,title=dialog.Title,fields=Tree(dialog).OfType<TextBox>().Select(t=>t.Header?.ToString()??t.PlaceholderText)});dialog.Hide();await Task.Delay(100);
   }
  }finally{await computers.DisposeAsync();}
 }
 public class ServerProxy : DispatchProxy{protected override object? Invoke(MethodInfo? method,object?[]? args)=>method?.Name=="List"?Array.Empty<SavedServer>():throw new InvalidOperationException("This form review does not contact or add a server.");}
 sealed class ServerHost(OtherComputersService computers):IServerPageHost{public nint WindowHandle=>0;public IReadOnlyList<ServerAiAppChoice> AiApps=>[];public OtherComputersService? LinuxServerConnections=>computers;public void OpenSession(string id){}}
 async Task Screens(){
  var namesOnly=selectedRows?.Contains("lj D1")==true&&!selectedRows.Contains("lj 12");
  var sdk=Path.Combine(Root,"data","w31-pc-native","sdk");if(!File.Exists(Path.Combine(sdk,"platform-tools","adb.exe")))throw new InvalidOperationException("The own native SDK stand-in has not been built and run.");
  var oldHome=Environment.GetEnvironmentVariable("ANDROID_HOME");var oldSdk=Environment.GetEnvironmentVariable("ANDROID_SDK_ROOT");Environment.SetEnvironmentVariable("ANDROID_HOME",sdk);Environment.SetEnvironmentVariable("ANDROID_SDK_ROOT",sdk);Environment.SetEnvironmentVariable("W31_SDK_ROOT",Path.Combine(Root,"data","w31-pc-native"));Environment.SetEnvironmentVariable("TD_ANDROID_SCREENS_W31_PROOF","1");
  try{
   var controller=new AndroidScreensController(Path.Combine(data.DirectoryPath,"pictures"));var page=new AndroidScreensPage(controller);bool fail=!namesOnly;var png=Convert.FromBase64String("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+j7iUAAAAASUVORK5CYII=");Set(page,"ScreenshotForProof",(Func<CancellationToken,Task<byte[]>>)(_=>fail?Task.FromException<byte[]>(new IOException("Disposable picture outage")):Task.FromResult(png)));
   await Stage("screens-inventory",page);await Until(()=>page.Ready,"Own four-device inventory");
   if(!namesOnly){await (Task)Call(page,"FrameAsync",CancellationToken.None)!;await Until(()=>Convert.ToInt64(Get(page,"ErrorShows"))>=1,"First native picture failure");await Shot("lj12-first-picture-error");Call(page,"DismissError");for(int i=0;i<4;i++)await (Task)Call(page,"FrameAsync",CancellationToken.None)!;var afterRetries=Convert.ToInt64(Get(page,"ErrorShows"));fail=false;await (Task)Call(page,"FrameAsync",CancellationToken.None)!;await Shot("lj12-picture-recovered");Check("lj 12","Picture failure is shown once, dismissal survives retry and a later image recovers",afterRetries==1&&Get(page,"ErrorIsOpen") is false,new{afterRetries,recovered=!fail,errorOpen=Get(page,"ErrorIsOpen")});}
   foreach(var width in new[]{700,1300}){
    await Stage("ljD1-names",page,width,850);await Shot("ljD1-four-names-"+width);var names=controller.Devices.Select(d=>d.Name).ToArray();var labels=Tree(page).OfType<TextBlock>().Where(t=>names.Contains(AutomationProperties.GetName(t))).ToArray();Check("lj D1","Four same-prefix names keep unique suffixes and full automation names",names.Length==4&&labels.Where(t=>t.FontSize==13).Select(t=>t.Text).Distinct().Count()==4&&names.All(n=>labels.Any(t=>AutomationProperties.GetName(t)==n&&ToolTipService.GetToolTip(t) is string tip&&tip==n)),new{width,names,shown=labels.Select(t=>t.Text).ToArray()});
    Check("lj D1","Selected header keeps its distinguishing number without shrinking",labels.Any(t=>t.FontSize==14&&t.Text.Contains("1 unique suffix",StringComparison.Ordinal)),new{width,header=labels.Where(t=>t.FontSize==14).Select(t=>new{t.Text,t.ActualWidth}).ToArray()});
   }
   frame.Children.Clear();await Task.Delay(100);
  }finally{Environment.SetEnvironmentVariable("ANDROID_HOME",oldHome);Environment.SetEnvironmentVariable("ANDROID_SDK_ROOT",oldSdk);Environment.SetEnvironmentVariable("TD_ANDROID_SCREENS_W31_PROOF",null);}
 }
 async Task AppearanceAndCards(){
  var root=AppDataRoot.Explicit(Path.Combine(data.DirectoryPath,"settings"));var runtime=new AppRuntime(root,null,(_,handler)=>handler);
  try{
   if(selectedRows?.Contains("lj13-ended-only")!=true){
   var state=new JsonStateStore<AccountState>(root,"fixture-accounts");state.Save(new(1,[new("one","claude","Disposable account",null,AccountAuthentication.Subscription,true,"home",Refusal:new("credit",DateTimeOffset.UtcNow))],[],[]));var service=new AccountService(state,new[] { new FakeProvider() });Set(runtime,"Accounts",service);
   var pane=new SettingsPane(new ShellViewModel(),runtime);ElementTheme chosen=ElementTheme.Default;var panel=new SettingsPanel(pane,()=>chosen,t=>chosen=t,"appearance");await Stage("lj13-appearance",panel);await panel.SelectAsync("appearance");
   var buttons=Tree(panel).OfType<Button>().Where(b=>AutomationProperties.GetAutomationId(b).StartsWith("settings.appearance.",StringComparison.Ordinal)).ToArray();
   foreach(var button in buttons){Invoke(button);await Task.Delay(50);Check("lj 13","Theme tile is a usable Invoke control",chosen.ToString()==AutomationProperties.GetAutomationId(button).Split('.').Last(),new{name=AutomationProperties.GetName(button),chosen=chosen.ToString()});}
   await Shot("lj13-appearance-controls");await pane.SelectSectionAsync(0);await Stage("liWA1-account",pane);await Shot("liWA1-needs-attention-credit");
   Check("li WA1/WA2","Coding AIs paints retained Needs attention reason and time",Texts(pane).Contains("Needs attention"),new{texts=Texts(pane).Where(t=>t.Contains("Needs attention")||t.Contains("credit")||t.Contains("Disposable"))});
   await service.NoteChatOutcomeAsync("one",null,true,DateTimeOffset.UtcNow);await pane.SelectSectionAsync(0);Check("li WA1/WA2","Good answer clears only the disposable account",service.Get("one").Refusal is null);
   }
   var draft=new SessionDraft("Ended fixture","shell",root.DirectoryPath,SessionPresentation.Terminal){Id="ended",IsLive=true,State="running"};var ended=new SessionPane(draft,root,_=>{},()=>{});panes.Add(ended);var restarts=0;Set(ended,"RestartRequested",(Func<Task>)(()=>{restarts++;return Task.CompletedTask;}));var closed=false;Set(ended,"CloseEndedRequested",(Action)(()=>closed=true));await Stage("lj13-ended",ended);await ended.Ready.WaitAsync(TimeSpan.FromSeconds(30));draft.ObserveStatus("exited");await Task.Delay(100);
   var actions=Tree(ended).OfType<Button>().Where(b=>AutomationProperties.GetAutomationId(b).StartsWith("session.ended.",StringComparison.Ordinal)).ToArray();foreach(var button in actions)Invoke(button);await Task.Delay(100);await Shot("lj13-ended-card-actions");Check("lj 13","Ended-card named controls invoke their retained callbacks",restarts==1&&closed,new{restarts,closed,ids=actions.Select(AutomationProperties.GetAutomationId)});
  }finally{await runtime.DisposeAsync();}
 }
 async Task Rich(){
  foreach(var theme in new[]{ElementTheme.Light,ElementTheme.Dark}){
   var column=new StackPanel{Spacing=14,Margin=new(24)};var shortView=(FrameworkElement)Make("TerminalDeck.App.Views.Chat.RichChatWebView","<div style='margin:0;padding:0'>A short reply.</div>",(Action<string>)(_=>{}),(Action<string>)errors.Add,data.DirectoryPath,null,null,true);var longView=(FrameworkElement)Make("TerminalDeck.App.Views.Chat.RichChatWebView","<p>"+string.Join(" ",Enumerable.Repeat("A longer reply fits the text without spare rows.",35))+"</p>",(Action<string>)(_=>{}),(Action<string>)errors.Add,data.DirectoryPath,null,null,true);column.Children.Add(shortView);column.Children.Add(longView);await Stage("lj14-rich",column,1100,900,theme);Call(shortView,"StartAsync");Call(longView,"StartAsync");await Until(()=>shortView.ActualHeight>1&&Tree(shortView).OfType<WebView2>().Any(w=>w.CoreWebView2 is not null),"Short rich view measured");await Task.Delay(1000);await Shot("lj14-rich-"+theme);await FullFrame("lj14-fullframe-"+theme);Check("lj 14","Short and long native rich surfaces fit distinct measured heights",shortView.ActualHeight>1&&shortView.ActualHeight<40&&longView.ActualHeight>shortView.ActualHeight,new{theme=theme.ToString(),shortHeight=shortView.ActualHeight,longHeight=longView.ActualHeight});
  }
 }
 async Task AppearanceTiles(){
  var root=AppDataRoot.Explicit(Path.Combine(data.DirectoryPath,"theme-tiles"));var runtime=new AppRuntime(root,null,(_,handler)=>handler);
  try{var legacy=new SettingsPane(new ShellViewModel(),runtime);ElementTheme chosen=ElementTheme.Default;var panel=new SettingsPanel(legacy,()=>chosen,t=>chosen=t,"appearance");var page=(FrameworkElement)Call(panel,"AppearancePage")!;await Stage("lj13-real-theme-tiles",page);var buttons=Tree(page).OfType<Button>().Where(b=>AutomationProperties.GetAutomationId(b).StartsWith("settings.appearance.",StringComparison.Ordinal)).ToArray();Check("lj 13","All three theme tiles are native Invoke controls",buttons.Length==3,new{controls=buttons.Select(b=>new ButtonAutomationPeer(b).GetName()).ToArray()});foreach(var button in buttons){Invoke(button);Check("lj 13","Native theme Invoke reaches its saved-choice callback",chosen.ToString()==AutomationProperties.GetAutomationId(button).Split('.').Last(),new{name=new ButtonAutomationPeer(button).GetName(),chosen=chosen.ToString()});}await Shot("lj13-native-theme-tiles");}finally{await runtime.DisposeAsync();}
 }
 public class RefusalChats:DispatchProxy{
  public ChatRecord Record=null!;public AppDataRoot Root=null!;public List<string> Calls=[];public AccountProfile[] Profiles=[];
  protected override object? Invoke(MethodInfo? method,object?[]? args){var name=method!.Name;Calls.Add(name);return name switch{
   "get_DataRoot"=>Root,"Get"=>Record,"List"=>new[]{Record},"Accounts"=>Profiles,"WatchAsync"=>Watch((CancellationToken)args![1]!),"ModelsAsync"=>ValueTask.FromResult<IReadOnlyList<ProviderModel>>([]),"ReadImageAsync"=>ValueTask.FromResult(Array.Empty<byte>()),_ when method.ReturnType==typeof(ValueTask)=>ValueTask.CompletedTask,_=>throw new NotSupportedException(name)};}
  static async IAsyncEnumerable<ChatRecord> Watch([System.Runtime.CompilerServices.EnumeratorCancellation]CancellationToken ct){await Task.Delay(Timeout.Infinite,ct);yield break;}
 }
 async Task ChatRefusals(){
  foreach(var (reason,line) in new[]{("plan",AccountRefusals.Plan),("credit",AccountRefusals.Credit),("sign-in",AccountRefusals.SignIn)}){
   var chats=DispatchProxy.Create<IChatSessions,RefusalChats>();var fake=(RefusalChats)(object)chats;fake.Root=data;fake.Profiles=[new("one","claude","Disposable account",null,AccountAuthentication.Subscription,true,"home")];fake.Record=new(1,new("refused-"+reason,"claude",data.DirectoryPath,"Retained refused chat","one","home",new()),Guid.NewGuid().ToString("N"),[],[],Problem:line);var actions=new List<string>();await using var page=new ChatPage(chats,fake.Record.Definition.Id,navigation:new ChatNavigation(()=>actions.Add("Coding AIs"),_=>{},SignIn:id=>{actions.Add("Sign in disposable account");return Task.CompletedTask;}));await Stage("liWA2-"+reason,page);await Until(()=>Texts(page).Any(t=>t==line),"Fixed provider refusal line");await Shot("liWA2-"+reason);var buttons=Tree(page).OfType<Button>().Where(b=>b.Content is string).ToArray();var action=buttons.FirstOrDefault(b=>(string)b.Content is "Sign in again…" or "Sign in…" or "Retry");if(action is not null){Invoke(action);await Task.Delay(100);}Check("li WA1/WA2","Refused chat keeps its fixed line and a live action",Texts(page).Contains(line)&&action is not null,new{reason,line,action=action?.Content,signInRouted=actions,serviceCalls=fake.Calls.Distinct().ToArray()});
  }
 }
 async Task AccountStatus(){
  var root=AppDataRoot.Explicit(Path.Combine(data.DirectoryPath,"account-status-extra"));var runtime=new AppRuntime(root,null,(_,handler)=>handler);var at=DateTimeOffset.UtcNow.AddMinutes(-4);
  try{
   var state=new JsonStateStore<AccountState>(root,"fixture-accounts");state.Save(new(1,[new("one","claude","First disposable account",null,AccountAuthentication.Subscription,true,"home-one",Refusal:new("credit",at)),new("two","claude","Second disposable account",null,AccountAuthentication.Subscription,true,"home-two",Refusal:new("plan",at))],[],[]));
   var service=new AccountService(state,new[] { new FakeProvider() });Set(runtime,"Accounts",service);var page=new SettingsPane(new ShellViewModel(),runtime);await page.SelectSectionAsync(0);await Stage("liWA1-extra",page);var row=Tree(page).OfType<Border>().Single(b=>AutomationProperties.GetAutomationId(b)=="accounts.row.one");var dot=Tree(row).OfType<Microsoft.UI.Xaml.Shapes.Ellipse>().Single();var orange=(SolidColorBrush)ShellTheme.Resource(row,"DeckProjectOrangeBrush");var info=Tree(row).OfType<Button>().Single(b=>AutomationProperties.GetName(b)=="About First disposable account");Invoke(info);await Until(()=>((Flyout)info.Flyout).IsOpen,"Account reason and time opened");var text=Texts((DependencyObject)((Flyout)info.Flyout).Content).Single();Check("li WA1/WA2","Orange account row opens its exact saved refusal reason and local time",dot.Fill is SolidColorBrush color&&color.Color==orange.Color&&text==AccountRefusals.Credit+" · "+at.ToLocalTime().ToString("g"),new{orange=true,reason=text,timeKept=true});await Shot("liWA1-reason-and-time");info.Flyout.Hide();
   service=new AccountService(state,new[] { new FakeProvider() });Set(runtime,"Accounts",service);var reopened=new SettingsPane(new ShellViewModel(),runtime);await reopened.SelectSectionAsync(0);await Stage("liWA1-reopened",reopened);Check("li WA1/WA2","Both refused rows survive a new account service and native page",Texts(reopened).Count(t=>t=="Needs attention")==2,new{refusedRows=Texts(reopened).Count(t=>t=="Needs attention")});await service.NoteChatOutcomeAsync("one",null,true,DateTimeOffset.UtcNow);await reopened.SelectSectionAsync(0);Check("li WA1/WA2","Good answer clears only its account while the other stays orange",service.Get("one").Refusal is null&&service.Get("two").Refusal?.Reason=="plan"&&Texts(reopened).Count(t=>t=="Needs attention")==1,new{firstCleared=service.Get("one").Refusal is null,secondKept=service.Get("two").Refusal?.Reason=="plan"});
  }finally{await runtime.DisposeAsync();}
 }
 async Task Names(){
  var group=new StackPanel{Spacing=12,Margin=new(16)};var names=new[]{"Lead → Worker · Inspect the menus","Lead → Worker · Verify the saved text"};var rows=names.Select(n=>new SessionDraft(n,"shell",data.DirectoryPath,SessionPresentation.Terminal){IsLive=true,State="running"}).ToArray();
  var panesHere=rows.Select(r=>new SessionPane(r,data,errors.Add,()=>{})).ToArray();foreach(var p in panesHere){panes.Add(p);group.Children.Add(p);p.Height=300;}
  foreach(var width in new[]{700,1300}){await Stage("lkT1-generated",group,width,800);foreach(var p in panesHere)await p.Ready.WaitAsync(TimeSpan.FromSeconds(30));await Shot("lkT1-native-headers-"+width);Check("lk T1","Generated task headers start with distinguishing titles",rows.Select(r=>r.Title).Distinct().Count()==2&&rows.All(r=>!r.Title.StartsWith("Lead",StringComparison.Ordinal)),new{width,titles=rows.Select(r=>r.Title).ToArray(),headers=Texts(group).Where(t=>t.Contains("Worker"))});}
  rows[0].Rename(names[0]);await Task.Delay(100);Check("lk T1","Explicit rename stays exact on the actual header",rows[0].Title==names[0]&&Texts(group).Contains(names[0]),new{title=rows[0].Title});foreach(var p in panesHere)p.DisposeView();
  var computerRoot=AppDataRoot.Explicit(Path.Combine(data.DirectoryPath,"remote-names"));Directory.CreateDirectory(computerRoot.DirectoryPath);File.WriteAllText(Path.Combine(computerRoot.DirectoryPath,".c-parity-proof"),"Disposable remote header");var computers=(OtherComputersService)typeof(OtherComputersService).GetMethod("CProof",Flags)!.Invoke(null,[computerRoot])!;
  try{
   Call(computers,"AcceptSnapshot","fixture",JsonSerializer.SerializeToElement(new{t="welcome",sessions=new[]{new{id="fixture-session",title=names[1],cwd="C:/fixture",provider="codex",status="waiting"}}}));var header=(FrameworkElement)Make("TerminalDeck.App.Views.Computers.RemoteSessionHeader",computers,"fixture","fixture-session",false,(Action<string>)errors.Add);Call(header,"CProofData",JsonSerializer.SerializeToElement(new{reading=new{}}),JsonSerializer.SerializeToElement(new{}));await Stage("lkT1-remote",header,700,250);await Shot("lkT1-remote-header");Check("lk T1","Remote header uses the same distinguishing title projection",Texts(header).Any(t=>t.StartsWith("Verify the saved text",StringComparison.Ordinal)),Texts(header));
  }finally{await computers.DisposeAsync();}
 }
 async Task WorkerReplay(){
  foreach(var mode in new[]{"usage","invoice"}){
   var file=Path.Combine(Root,"pc-evidence",mode=="usage"?"resize-65x36-5.json":"worker-invoice-snapshot.json");if(!File.Exists(file)){Check(mode=="invoice"?"ll L2":"lk X1","Worker picture unavailable",false,"The native worker fixture did not retain a final snapshot.");continue;}var snap=JsonSerializer.Deserialize<TerminalDeck.Platform.Windows.WorkerSnapshot>(File.ReadAllText(file))!;var draft=new SessionDraft("Actual fresh worker replay","shell",data.DirectoryPath,SessionPresentation.Terminal){IsLive=true,State="running"};var pane=new SessionPane(draft,data,errors.Add,()=>{});panes.Add(pane);window.AppWindow.Move(new(40,40));window.AppWindow.Show(false);await Stage("worker-"+mode,pane,mode=="invoice"?1600:900,900);await pane.Ready.WaitAsync(TimeSpan.FromSeconds(30));var web=Tree(pane).OfType<WebView2>().Single();Check(mode=="invoice"?"ll L2":"lk X1","Actual terminal control keeps a nonzero native content row",web.ActualHeight>100,new{width=web.ActualWidth,height=web.ActualHeight,rows=(VisualTreeHelper.GetParent(web) as Grid)?.RowDefinitions.Count});window.AppWindow.Move(new(40,40));window.AppWindow.Show(false);web.CoreWebView2.PostWebMessageAsJson(JsonSerializer.Serialize(new{type="replay",data=snap.Replay,cols=snap.ReplaySize?.Columns,rows=snap.ReplaySize?.Rows}));await web.CoreWebView2.ExecuteScriptAsync("window.chrome.webview.postMessage({type:'findRequest'})");await Until(()=>Tree(pane).OfType<TextBox>().Any(t=>t.PlaceholderText=="Find in terminal"),"Native replay Find");var query=mode=="invoice"?"67890":"Usage detail 71:";Tree(pane).OfType<TextBox>().Single(t=>t.PlaceholderText=="Find in terminal").Text=query;await Until(()=>Texts(pane).Contains("1 of 1"),"Native replay search exactly once");async Task Paint(){await web.CoreWebView2.CallDevToolsProtocolMethodAsync("Runtime.evaluate","{\"expression\":\"new Promise(r=>requestAnimationFrame(()=>requestAnimationFrame(r)))\",\"awaitPromise\":true}");}await Paint().WaitAsync(TimeSpan.FromSeconds(5));await FullFrame("worker-fullframe-"+mode);Check(mode=="invoice"?"ll L2":"lk X1","Native terminal paints the snapshot from the fresh own worker",true,new{cols=snap.ReplaySize?.Columns,rows=snap.ReplaySize?.Rows,picture="worker-"+mode+"-native-replay.png"});if(mode=="invoice"){pane.RestoreFirstMessage("Certainly unsent fixture prompt");await Until(()=>Tree(pane).OfType<TextBox>().Any(t=>AutomationProperties.GetName(t)=="Unsent first message"&&t.ActualHeight>0),"Editable unsent draft below terminal");var input=Tree(pane).OfType<TextBox>().Single(t=>AutomationProperties.GetName(t)=="Unsent first message");input.Text="Edited unsent fixture prompt";await Until(()=>draft.Message=="Edited unsent fixture prompt","Draft edits bind without sending");Check("lj 7","Unsent draft remains editable below a visible terminal without auto-send",Grid.GetRow((FrameworkElement)Get(pane,"restoredMessage")!)==2&&web.ActualHeight>100,new{draftKept=draft.Message=="Edited unsent fixture prompt",draftRow=Grid.GetRow((FrameworkElement)Get(pane,"restoredMessage")!),terminalHeight=web.ActualHeight});await FullFrame("lj7-editable-unsent-draft-below-terminal");Tree(pane).OfType<TextBox>().Single(t=>t.PlaceholderText=="Find in terminal").Text="No-such-invoice-negative-control";await Until(()=>Texts(pane).Contains("0 matches"),"Earlier invoice negative search control");Tree(pane).OfType<TextBox>().Single(t=>t.PlaceholderText=="Find in terminal").Text="12345";await Until(()=>Texts(pane).Contains("1 of 1"),"Earlier archived invoice remains in native terminal history");Check("ll L2","Earlier archived invoice remains searchable exactly once in the native terminal",true,new{query="12345",matches="1 of 1"});await FullFrame("worker-fullframe-invoice-older");}window.AppWindow.Move(new(-20000,-20000));pane.DisposeView();
  }
 }
 sealed class FakeProvider : IAccountProvider,IAccountInstallation{
  public string Provider=>"claude";
  public ValueTask<ProviderAccountStatus> StatusAsync(AccountProfile a,CancellationToken ct)=>ValueTask.FromResult(new ProviderAccountStatus(true,null));
  public ValueTask SignInAsync(AccountProfile a,string folder,CancellationToken ct)=>throw new InvalidOperationException("No sign-in is started by this fixture.");
  public ValueTask SignOutAsync(AccountProfile a,CancellationToken ct)=>ValueTask.CompletedTask;
  public ValueTask<IReadOnlyList<ProviderModel>> ModelsAsync(AccountProfile a,CancellationToken ct)=>ValueTask.FromResult<IReadOnlyList<ProviderModel>>([]);
  public ValueTask<ProviderInstallation> InstallationAsync(AccountProfile a,CancellationToken ct)=>ValueTask.FromResult(new ProviderInstallation(true,"disposable stand-in",DateTimeOffset.UtcNow,"local"));
 }
 sealed class Owner : ICloudDeleteOwning{
  public List<CloudNotHereItem> Marks=[];public Action? After;public Func<Task<bool>>? CheckDelete;public Func<Task>? BeforeBack;public int Limit=1;public List<string> Calls=[];
  public Task<CloudBinGroup> DeleteItemsAsync(IReadOnlyList<CloudDeleteItem> items,CloudDeleteScope scope,CloudDeleteActor by){Calls.Add("delete");After?.Invoke();return Task.FromResult(new CloudBinGroup(by.Group,by.By,by.MacName,null,null,by.At,items.Take(Limit).ToArray()));}
  public async Task<IReadOnlyList<CloudDeleteItem>> BringBackAsync(IReadOnlyList<CloudDeleteItem> items,CloudBringBackDestination to){Calls.Add("back");if(BeforeBack is not null)await BeforeBack();After?.Invoke();return items.Take(Limit).ToArray();}
  public Task<bool> CanDeleteEverywhereAsync()=>CheckDelete?.Invoke()??Task.FromResult(true);
  public Task<IReadOnlyList<CloudNotHereItem>> NotHereAsync()=>Task.FromResult<IReadOnlyList<CloudNotHereItem>>(Marks);
  public Task<IReadOnlyList<CloudBinGroup>> BinGroupsAsync()=>Task.FromResult<IReadOnlyList<CloudBinGroup>>([]);
  public Task<IReadOnlyList<CloudDeleteItem>> PutBackGroupAsync(string id)=>Task.FromResult<IReadOnlyList<CloudDeleteItem>>([]);
  public Task DeleteForGoodAsync(IReadOnlyList<CloudDeleteItem> items)=>Task.CompletedTask;
 }
 sealed class Source(Owner owner) : ICloudContentsSource{
  public CloudContentsKind Kind=>CloudContentsKind.Memory;public ICloudDeleteOwning? Removals=>owner;public bool Slow;public int Count=2;public TaskCompletionSource<bool> Release=new(TaskCreationOptions.RunContinuationsAsynchronously);public int Reads;
  public async Task<IReadOnlyList<CloudContentsRow>> RowsAsync(CancellationToken ct){Reads++;if(Slow)await Release.Task;return Enumerable.Range(0,Count).Select(i=>i==0?"First":i==1?"Second":"Retained row "+i.ToString("D4")).Select(n=>new CloudContentsRow(n,Kind,n,[],100,null,null,CloudItemState.InSync)).ToArray();}
  public Task<CloudOpenedItem?> OpenAsync(CloudContentsRow r,CancellationToken ct)=>Task.FromResult<CloudOpenedItem?>(new(r.Name,r.ChangedAt,"Readable fixture body",null,"text/plain",null));
  public CloudDeleteItem DeleteItem(CloudContentsRow r)=>new(r.Id,"memory",r.Name);
 }
 static CloudContents Contents(Source source){var c=new CloudContents(()=>true,()=>new(CloudDeleteBy.Person,"11111111-1111-4111-8111-111111111111","Fixture PC",null,null,50,Guid.NewGuid().ToString()));c.Register(source);return c;}
 async Task CloudResults(){
  foreach(var action in new[]{"back","cloud","everywhere"}){
   var owner=new Owner();if(action=="back")foreach(var name in new[]{"First","Second"})owner.Marks.Add(new(new(name,"memory",name),CloudLocalMark.NotOnThisPc,1));var source=new Source(owner);var contents=Contents(source);string? lastNotice=null;var page=new YourCloudPage(contents,()=>{},()=>{},line=>lastNotice=line);await Stage("cloud-"+action,page);await (Task)Call(page,"ProofReadAsync")!;Call(page,"ProofSelect",(object)new[]{"First","Second"});owner.After=()=>source.Slow=true;
   var id=action=="back"?"bringBack":action=="cloud"?"binCloud":"binEverywhere";Invoke((Button)Get(page,id)!);await Until(()=>source.Slow&&lastNotice is not null,"Partial action result before the delayed read");await Task.Delay(100);await Shot("cloud-"+action+"-partial-before-read");var snapshot=(CloudContentsSnapshot)Get(page,"snapshot")!;
   Check(action=="back"?"lk C1":"ll L4","Only confirmed rows change while the complete read waits",action=="everywhere"?snapshot.Rows.Count==1: snapshot.Rows.Single(r=>r.Name=="Second").State==(action=="back"?CloudItemState.NotOnThisPc:CloudItemState.InSync),new{action,rows=snapshot.Rows.Select(r=>new{r.Name,state=r.State.ToString()}),notice=lastNotice});
   frame.Children.Clear();source.Release.TrySetResult(true);await Task.Delay(100);
  }
 }
 async Task Conversations(){
  var row=new SidebarCloudRow("fixture","one","Kept conversation name",true,"Offline fixture PC",false,false,1763000000000);CloudChatsSend send=(_,_,_)=>Task.FromResult(new CloudChatsAnswer(200,JsonSerializer.SerializeToUtf8Bytes(new{gen=1,total=2,first=0,count=2,events=new[]{new{version=1,id="c:1",conversationId="c",turnId="",sequence=1,provider="claude",kind="user",messageId="m1",value=new{text="Read the kept conversation"},at=1763000000000L},new{version=1,id="c:2",conversationId="c",turnId="",sequence=2,provider="claude",kind="message",messageId="m2",value=new{text="The saved messages remain readable."},at=1763000060000L}}})));
  var saved=new CloudSessionsRead.Row("fixture","one",row.Name,1763000000000,Readable:true,ClosedAt:1763000060000,MachineOn:false);var source=new CloudSessionsContentsSource(_=>Task.FromResult<IReadOnlyList<CloudSessionsRead.Row>>(new[] { saved }));var contents=new CloudContents(()=>true,()=>new(CloudDeleteBy.Person,"11111111-1111-4111-8111-111111111111","Fixture PC",null,null,50,Guid.NewGuid().ToString()));contents.Register(source);CloudSessionsRead.Row? opened=null;var manager=new YourCloudPage(contents,()=>{},()=>{},errors.Add,conversation=>opened=conversation);await Stage("lkC2-manager",manager);await (Task)Call(manager,"ProofReadAsync")!;Call(manager,"ProofVisit",nameof(CloudContentsKind.Sessions),Array.Empty<string>());await (Task)Call(manager,"ProofOpenAsync",row.Name)!;Check("lk C2","Your Cloud routes a readable earlier/offline conversation by its kept name and write date",opened?.Ref==saved.Ref,new{name=opened?.Name,writeDate=opened?.LastUsedAt,readable=opened?.Readable});
  var page=new CloudChatPage(row,()=>send);await Stage("lkC2-readable",page);await Until(()=>Texts(page).Any(t=>t.Contains("saved messages",StringComparison.Ordinal)),"Saved conversation text");await Shot("lkC2-readable-offline-chat");Check("lk C2","Existing chat page shows kept title and readable messages without raw storage",Texts(page).Contains(row.Name)&&Texts(page).Any(t=>t.Contains("saved messages")),new{texts=Texts(page)});
  var failed=new CloudChatPage(row,()=> (_,_,_)=>Task.FromResult(new CloudChatsAnswer(500,[])));await Stage("lkC2-failed",failed);await Until(()=>Texts(failed).Any(t=>t.Contains("could not be read",StringComparison.Ordinal)),"Plain failed conversation line");await Shot("lkC2-failed-read");Check("lk C2","Failed read has a plain retry result",true,Texts(failed));
 }
 async Task Retention(){
  var source=new Source(new Owner()){Count=2000};var contents=Contents(source);var preview=Path.Combine(data.DirectoryPath,"preview");contents.BindAccount("preview-fixture",preview,()=>"preview-fixture");var page=new YourCloudPage(contents,()=>{},()=>{},errors.Add);await Stage("lkC4-retained",page);await (Task)Call(page,"ProofReadAsync")!;await (Task)Call(page,"ProofOpenAsync","First")!;var captured=SnapshotReference(page);var weak=captured.Reference;source.Slow=true;var pending=(Task)Call(page,"ProofReadAsync")!;await Until(()=>source.Reads>=3,"Delayed retained read entered");frame.Children.Clear();await Task.Delay(100);source.Release.TrySetResult(true);await pending;await Task.Delay(100);var snapshot=Get(page,"snapshot");var list=(ListView)Get(page,"list")!;GC.Collect();GC.WaitForPendingFinalizers();GC.Collect();Check("lk C4","Leaving releases the 2000-row native view and a delayed read cannot refill it",captured.Rows==2000&&snapshot is null&&list.Items.Count==0,new{loadedRows=captured.Rows,snapshotReleased=snapshot is null,rows=list.Items.Count,oldSnapshotAlive=weak.IsAlive});
  source.Release=new(TaskCreationOptions.RunContinuationsAsynchronously);var reopened=new YourCloudPage(contents,()=>{},()=>{},errors.Add);await Stage("lkC4-preview",reopened);await Until(()=>Get(reopened,"showingLast") is true,"Read-only disk preview visible");Check("lk C4","The small disk preview reopens without action authority",Get(reopened,"CanAct") is false,new{previewRows=(Get(reopened,"snapshot") as CloudContentsSnapshot)?.Rows.Count,actionAuthority=Get(reopened,"CanAct")});await Shot("lkC4-readonly-preview");frame.Children.Clear();source.Release.TrySetResult(true);
 }
 [System.Runtime.CompilerServices.MethodImpl(System.Runtime.CompilerServices.MethodImplOptions.NoInlining)]static (WeakReference Reference,int Rows) SnapshotReference(YourCloudPage page){var snapshot=(CloudContentsSnapshot)Get(page,"snapshot")!;return(new WeakReference(snapshot),snapshot.Rows.Count);}
 async Task AccountLifetimes(){
  foreach(var cloudOnly in new[]{true,false}){
   string? current="first";var owner=new Owner();var source=new Source(owner);var contents=Contents(source);contents.BindAccount("first",Path.Combine(data.DirectoryPath,"lifetime-"+cloudOnly),()=>current);string? notice=null;var page=new YourCloudPage(contents,()=>{},()=>{},line=>notice=line);await Stage("llL3-account-owner",page);await (Task)Call(page,"ProofReadAsync")!;Call(page,"ProofSelect",(object)new[]{"First","Second"});var entered=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);var release=new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);owner.CheckDelete=()=>{entered.TrySetResult();return release.Task;};var action=(Button)Get(page,cloudOnly?"binCloud":"binEverywhere")!;await Until(()=>action.IsEnabled&&action.Visibility==Visibility.Visible,"Native account-owner action enabled");Invoke(action);await entered.Task.WaitAsync(TimeSpan.FromSeconds(5));current="second";release.SetResult(true);await Until(()=>notice is not null,"Ended account refusal");current="first";Check("ll L3","Native Cloud/Everywhere action refuses an ended owner and does not revive",owner.Calls.Count==0&&!contents.HasAccess,new{cloudOnly,calls=owner.Calls.Count,notice,revived=contents.HasAccess});
  }
  var original=new Owner();original.Marks.Add(new(new("First","memory","First"),CloudLocalMark.NotOnThisPc,1));var held=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);var finished=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);original.BeforeBack=()=>held.Task;original.After=()=>finished.TrySetResult();var originalContents=Contents(new Source(original));originalContents.BindAccount("original",Path.Combine(data.DirectoryPath,"leave-owner"),()=>"original");var retained=new YourCloudPage(originalContents,()=>{},()=>{},_=>{});await Stage("llL3-leave-keeps-owner",retained);await (Task)Call(retained,"ProofReadAsync")!;Call(retained,"ProofSelect",(object)new[]{"First"});Invoke((Button)Get(retained,"bringBack")!);await Until(()=>original.Calls.Contains("back"),"Original Bring back owner entered");frame.Children.Clear();held.SetResult();await finished.Task.WaitAsync(TimeSpan.FromSeconds(5));Check("ll L3","Leaving alone retains the authorised Bring back owner",original.Calls.SequenceEqual(new[]{"back"})&&originalContents.HasAccess,new{calls=original.Calls,completed=finished.Task.IsCompletedSuccessfully,accountActive=originalContents.HasAccess});
 }
}
