# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Runtime.WindowsRuntime
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class WxDpi {
 [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr hwnd);
 [DllImport("user32.dll")] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
 [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window,out uint pid);
 public struct Rect { public int left,top,right,bottom; }
 [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr window,out Rect rect);
 [DllImport("user32.dll",CharSet=CharSet.Unicode)] static extern int GetClassName(IntPtr window,StringBuilder buffer,int count);
 delegate bool EnumWindow(IntPtr hwnd,IntPtr param);
 [DllImport("user32.dll")] static extern bool EnumWindows(EnumWindow visit,IntPtr param);
 [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hwnd);
 public static IntPtr CopyMenu(IntPtr owner,int x,int y) {
   uint pid; GetWindowThreadProcessId(owner,out pid);
   IntPtr menu=IntPtr.Zero; double scale=GetDpiForWindow(owner)/96.0;
   EnumWindows(delegate(IntPtr h,IntPtr unused) {
     uint other; GetWindowThreadProcessId(h,out other);
     if(other!=pid || h==owner || !IsWindowVisible(h))return true;
     var name=new StringBuilder(128); GetClassName(h,name,name.Capacity);
     if(!System.Text.RegularExpressions.Regex.IsMatch(name.ToString(),@"^Qt\d+QWindow(?:Popup|ToolSaveBits|Tool)$"))return true;
     Rect r;if(!GetWindowRect(h,out r) || (r.right-r.left)/scale<55 || (r.right-r.left)/scale>440 ||
       x<r.left-12*scale || x>r.right+12*scale || y<r.top-12*scale || y>r.bottom+12*scale)return true;
     menu=h;return false;
   },IntPtr.Zero);
   return menu;
 }
 public static bool SearchPopup(IntPtr window,IntPtr owner) {
   uint pid, other; GetWindowThreadProcessId(window,out pid); GetWindowThreadProcessId(owner,out other);
   var name=new StringBuilder(120); GetClassName(window,name,name.Capacity);
   if (pid!=other || !name.ToString().EndsWith("QWindowToolSaveBits",StringComparison.Ordinal)) return false;
   Rect a,b; if (!GetWindowRect(window,out a) || !GetWindowRect(owner,out b)) return false;
   double dpi=GetDpiForWindow(owner)/96.0, x=(a.left-b.left)/dpi, y=(a.top-b.top)/dpi, width=(a.right-a.left)/dpi;
   return x>=30 && x<=105 && y>=35 && y<=110 && width>=160 && width<=480 && a.right<=b.right && a.bottom<=b.bottom+10*dpi;
 }
}
'@
[void][WxDpi]::SetThreadDpiAwarenessContext([IntPtr]::new(-4))
$null=[Windows.Media.Ocr.OcrEngine,Windows.Foundation,ContentType=WindowsRuntime]
$null=[Windows.Globalization.Language,Windows.Globalization,ContentType=WindowsRuntime]
$null=[Windows.Graphics.Imaging.BitmapDecoder,Windows.Graphics.Imaging,ContentType=WindowsRuntime]
$null=[Windows.Graphics.Imaging.SoftwareBitmap,Windows.Graphics.Imaging,ContentType=WindowsRuntime]
$null=[Windows.Media.Ocr.OcrResult,Windows.Foundation,ContentType=WindowsRuntime]
$wxTask=[System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
    $_.Name -eq 'AsTask' -and $_.IsGenericMethod -and $_.GetParameters().Count -eq 1 -and
    $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
} | Select-Object -First 1
Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
public static class WxImage {
 static int Distance(Color a,Color b) {return Math.Max(Math.Abs(a.R-b.R),Math.Max(Math.Abs(a.G-b.G),Math.Abs(a.B-b.B)));}
 // Locate a thumbnail in the newest outgoing row. Its clipboard pixels are checked separately.
 public static Point PicturePoint(Bitmap screen, Bitmap image, double scale) {
   int w=(int)(screen.Width/(4*scale)), h=(int)(screen.Height/(4*scale));
   using(var small=new Bitmap(screen,w,h)) using(var reference=new Bitmap(image,7,7)) {
     var pixels=new Color[h,w]; var samples=new Color[7,7];
     for(int y=0;y<h;y++)for(int x=0;x<w;x++)pixels[y,x]=small.GetPixel(x,y);
     for(int y=0;y<7;y++)for(int x=0;x<7;x++)samples[y,x]=reference.GetPixel(x,y);
     // WeChat desaturates chat thumbnails. Clipboard verification uses the full-size image.
     int best=49*60; Point point=Point.Empty;
     for(int width=3;width<=w-10;width++) {
       int height=(int)Math.Round((double)width*image.Height/image.Width);
       if(height<2 || height>=h)continue;
       for(int right=w-24;right<=w-7;right++) for(int bottom=h-24;bottom<h;bottom++) {
         int left=right-width,top=bottom-height;
         if(left<0 || top<0)continue;
         int score=0;
         for(int y=0;y<7 && score<best;y++)for(int x=0;x<7;x++)
           score+=Distance(pixels[top+(2*y+1)*height/14,left+(2*x+1)*width/14],samples[y,x]);
         if(score<best){best=score;point=new Point(4*(left+width/2),4*(top+height/2));}
       }
     }
     return point;
   }
 }
 public static Bitmap Ink(Bitmap b,int threshold) {
   var output=new Bitmap(b.Width+32,b.Height+32);
   using(var g=Graphics.FromImage(output))g.Clear(Color.White);
   var bg=b.GetPixel(1,b.Height/2);
   for(int y=0;y<b.Height;y++)for(int x=0;x<b.Width;x++)
     if(Distance(bg,b.GetPixel(x,y))>=threshold)output.SetPixel(x+16,y+16,Color.Black);
   return output;
 }
 public static int Divider(Bitmap b,int step) {
   int best=-1,bestScore=0;
   for(int y=step;y<b.Height-step;y++) {
     int votes=0,total=0;
     for(int i=1;i<20;i++) {
       int x=i*b.Width/20;
       var mid=b.GetPixel(x,y);var top=b.GetPixel(x,y-step);var bot=b.GetPixel(x,y+step);
       int d=Math.Min(Distance(mid,top),Distance(mid,bot));
       if(d>=12 && Distance(top,bot)<=9){votes++;total+=Math.Min(d,90);}
     }
     if(votes>=18 && total>bestScore){best=y;bestScore=total;}
   }
   return best;
 }
 public static bool Blank(Bitmap b,double scale) {
   Color bg=b.GetPixel(b.Width-3,b.Height/2);
   for(int y=0;y<b.Height;y++)for(int x=0;x<b.Width;x++)
     if(Distance(b.GetPixel(x,y),bg)>15)return false;
   return true;
 }
 public static bool HasRedIndicator(Bitmap status) {
   int red=0;
   for(int y=0;y<status.Height;y+=2) for(int x=0;x<status.Width;x+=2) {
     Color p=status.GetPixel(x,y);
     if(p.R>175 && p.R-p.G>85 && p.R-p.B>75 && ++red>=8) return true;
   }
   return false;
 }
 public static bool DisabledSend(Bitmap label) {
   int background=0, text=0, size=label.Width*label.Height;
   for(int y=0;y<label.Height;y++)for(int x=0;x<label.Width;x++) {
     Color p=label.GetPixel(x,y);
     if(Math.Abs(p.R-p.G)>6 || Math.Abs(p.B-p.G)>6 || p.G<145)return false;
     if(p.G>=225 && p.G<=245)background++;
     if(p.G>=150 && p.G<=185)text++;
   }
   return background>size/3 && text>size/100;
 }
 public static Rectangle[] Outgoing(Bitmap b,double scale) {
   int w=b.Width/2,h=b.Height/2;
   bool[] green=new bool[w*h];
   for(int y=0;y<h;y++)for(int x=0;x<w;x++){
     Color p=b.GetPixel(x*2,y*2);
     green[y*w+x]=p.G>=100 && p.G-p.R>=26 && p.G-p.B>=27;
   }
   var boxes=new System.Collections.Generic.List<Rectangle>();
   int[] queue=new int[w*h];
   for(int start=0;start<green.Length;start++){
     if(!green[start])continue;
     int left=w,right=0,top=h,bottom=0,used=1;
     green[start]=false;queue[0]=start;
     for(int i=0;i<used;i++){
       int index=queue[i],x=index%w,y=index/w;
       left=Math.Min(left,x);right=Math.Max(right,x);top=Math.Min(top,y);bottom=Math.Max(bottom,y);
       for(int d=0;d<4;d++){
         int nx=x+(d==0?-1:d==1?1:0),ny=y+(d==2?-1:d==3?1:0);
         if(nx<0||nx>=w||ny<0||ny>=h||!green[ny*w+nx])continue;
         green[ny*w+nx]=false;queue[used++]=ny*w+nx;
       }
     }
     int width=(right-left+1)*2,height=(bottom-top+1)*2;
     double margin=(b.Width-right*2)/scale;
     if(margin>=36 && margin<=115 && width>=18*scale && height>=20*scale && bottom<h-1 &&
        used*4.0/(width*height)>0.48) boxes.Add(new Rectangle(left*2,top*2,width,height));
   }
   return boxes.ToArray();
 }
}
'@
function WxAwait($operation,[type]$type) {
    $task=$wxTask.MakeGenericMethod($type).Invoke($null,@($operation))
    $task.GetAwaiter().GetResult()
}
function WxVisionContext {
    $rect=New-Object EspaWindow+Rect
    $origin=New-Object EspaWindow+Point
    if (-not [EspaWindow]::GetClientRect($mainHandle,[ref]$rect) -or -not [EspaWindow]::ClientToScreen($mainHandle,[ref]$origin)) { throw '无法核对微信客户区。' }
    $scale=[WxDpi]::GetDpiForWindow($mainHandle)/96.0
    if ($scale -lt 1 -or $rect.Right -lt 540*$scale -or $rect.Bottom -lt 370*$scale) { throw '请展开并显示微信主窗口后再试。' }
    $ocr=[Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage([Windows.Globalization.Language]::new('zh-Hans'))
    if (-not $ocr) { throw '请安装 Windows 简体中文文字识别语言。' }
    $english=[Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage([Windows.Globalization.Language]::new('en-US'))
    @{ x=$origin.X;y=$origin.Y;scale=$scale;w=[int]($rect.Right/$scale);h=[int]($rect.Bottom/$scale);ocr=$ocr;english=$english }
}
function WxOwnedPoint([int]$px,[int]$py) {
    $pt=New-Object EspaWindow+Point
    $pt.X=$px; $pt.Y=$py
    $top=[EspaWindow]::GetAncestor([EspaWindow]::WindowFromPoint($pt),2)
    if ($copyPopup) { return $top -eq $copyPopup }
    $top -eq $mainHandle -or ($searchSurface -and [WxDpi]::SearchPopup($top,$mainHandle))
}
function WxCapture([double]$x,[double]$y,[double]$w,[double]$h) {
    WxRequireWindow
    $k=$view.scale
    $left=$view.x+[int]($x*$k); $top=$view.y+[int]($y*$k)
    $width=[int]($w*$k); $height=[int]($h*$k)
    if ($copyPopup) {
        $bounds=New-Object WxDpi+Rect
        if (-not [WxDpi]::GetWindowRect($copyPopup,[ref]$bounds) -or $left -lt $bounds.left -or $top -lt $bounds.top -or
            $left+$width -gt $bounds.right -or $top+$height -gt $bounds.bottom) { throw '复制菜单位置已变化。' }
    } elseif ($x -lt 0 -or $y -lt 0 -or $x+$w -gt $view.w -or $y+$h -gt $view.h) { throw '微信窗口布局已变化。' }
    if ($width -lt 1 -or $height -lt 1) { throw '无法核对空区域。' }
    foreach($dx in @(0,[int]($width/2),($width-1))) {
        foreach($dy in @(0,[int]($height/2),($height-1))) {
            if (-not (WxOwnedPoint ($left+$dx) ($top+$dy))) { throw '请将微信完整显示在前台，目标区域被遮挡。' }
        }
    }
    $bitmap=[Drawing.Bitmap]::new($width,$height)
    $graphics=[Drawing.Graphics]::FromImage($bitmap)
    try { $graphics.CopyFromScreen($left,$top,0,0,$bitmap.Size) } finally { $graphics.Dispose() }
    return $bitmap
}
function WxOcrLines($engine,$software,$x,$y,$density) {
    $result=WxAwait ($engine.RecognizeAsync($software)) ([Windows.Media.Ocr.OcrResult])
    foreach ($line in $result.Lines) {
        $words=@($line.Words)
        if (-not $words.Count) { continue }
        $first=$words[0].BoundingRect; $last=$words[-1].BoundingRect
        [pscustomobject]@{text=$line.Text;left=$x+$first.X/$density;right=$x+($last.X+$last.Width)/$density;
            y=$y+($first.Y+$first.Height/2)/$density}
    }
}
function WxContactLabels($primary,$english,[string]$contact) {
    $exact=@($english | Where-Object { (WxContactKey $_.text) -ceq $contact })
    foreach ($line in $primary) {
        # Both OCR passes must cover the whole label; an English substring of a longer name is ambiguous.
        $same=@($exact | Where-Object { [Math]::Abs($_.y-$line.y) -le 2 -and
            [Math]::Abs($_.left-$line.left) -le 2 -and [Math]::Abs($_.right-$line.right) -le 2 })
        if ($same.Count -eq 1) { $same[0] } else { $line }
    }
}
function WxReadRegion([double]$x,[double]$y,[double]$w,[double]$h,[switch]$Ink,[int]$Threshold=22,[double]$OcrScale=1,[string]$Contact) {
    $bmp=WxCapture $x $y $w $h
    if ($Ink) {
        $enhanced=[WxImage]::Ink($bmp,$Threshold); $bmp.Dispose(); $bmp=$enhanced
        $x-=16/$view.scale; $y-=16/$view.scale
    }
    if ($OcrScale -ne 1) {
        $scaled=[Drawing.Bitmap]::new($bmp,[int]($bmp.Width*$OcrScale),[int]($bmp.Height*$OcrScale))
        $bmp.Dispose(); $bmp=$scaled
    }
    $density=$OcrScale*$view.scale
    $mem=[IO.MemoryStream]::new()
    $stream=$null; $software=$null
    try {
        $bmp.Save($mem,[Drawing.Imaging.ImageFormat]::Png)
        $mem.Position=0; $stream=[System.IO.WindowsRuntimeStreamExtensions]::AsRandomAccessStream($mem)
        $decoder=WxAwait ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($stream)) ([Windows.Graphics.Imaging.BitmapDecoder])
        $software=WxAwait ($decoder.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap])
        $lines=@(WxOcrLines $view.ocr $software $x $y $density)
        if ($view.english -and $Contact -cmatch '^[\u0020-\u007E]+$' -and $Contact -match '[a-z]') {
            $latin=@(WxOcrLines $view.english $software $x $y $density)
            WxContactLabels $lines $latin $Contact
        } else { $lines }
    } finally {
        if ($software) {$software.Dispose()}; if($stream){$stream.Dispose()}; $mem.Dispose(); $bmp.Dispose()
    }
}
function WxGlyphs([string]$s) { return ($s -replace '\s','') }
function WxContactKey([string]$s) {
    return (($s.Trim() -replace '(?<=[\p{IsCJKUnifiedIdeographs}])\s+(?=[\p{IsCJKUnifiedIdeographs}])','') -replace '\s+',' ')
}
function WxVisualClick([double]$x,[double]$y) {
    WxRequireWindow
    $px=$view.x+[int]($x*$view.scale); $py=$view.y+[int]($y*$view.scale)
    if (-not (WxOwnedPoint $px $py) -or -not [EspaWindow]::SetCursorPos($px,$py)) { throw '微信目标控件不可见。' }
    [EspaWindow]::mouse_event(6,0,0,0,[UIntPtr]::Zero)
}
function WxSearchPanel {
    $pt=New-Object EspaWindow+Point
    $pt.X=$view.x+[int](110*$view.scale); $pt.Y=$view.y+[int](106*$view.scale)
    $popup=[EspaWindow]::GetAncestor([EspaWindow]::WindowFromPoint($pt),2)
    if (-not [WxDpi]::SearchPopup($popup,$mainHandle)) { return }
    $rect=New-Object WxDpi+Rect
    if (-not [WxDpi]::GetWindowRect($popup,[ref]$rect)) { return }
    @{left=($rect.left-$view.x)/$view.scale;right=($rect.right-$view.x)/$view.scale;
      top=($rect.top-$view.y)/$view.scale;bottom=[Math]::Min($view.h,($rect.bottom-$view.y)/$view.scale)}
}
function WxResultInPanel($lines,$panel,[string]$contact) {
    $section=''
    foreach($line in ($lines | Sort-Object y,left)) {
        $value=WxGlyphs $line.text
        if ($line.left -le $panel.left+60) {
            $section=WxResultSection $value $contact
        } elseif ((WxContactKey $line.text) -ceq (WxContactKey $contact)) {
            if ($section -eq 'otherChat') { throw '另有同名群聊或公众号，请使用唯一联系人备注。' }
            if ($section -eq 'contact') { $line }
        }
        if ($value -match '更多联系人|更多聯絡人|Morecontacts') { throw '搜索结果包含更多联系人，请使用唯一备注。' }
    }
}
function WxVisualSelect([string]$contact) {
    if ($contact -match '[|]|\s{2,}|(?<=[\p{IsCJKUnifiedIdeographs}])\s(?=[\p{IsCJKUnifiedIdeographs}])') { throw '请使用能在屏幕上精确区分的唯一联系人备注。' }
    $searchSurface=$true
    $panel=WxSearchPanel
    if (-not $panel) {
        $field=@(WxReadRegion 62 8 224 77 -Contact $contact)
        $labels=@($field | Where-Object { (WxGlyphs $_.text) -match '^(?:[QO0○]?(搜索|搜尋|Search)|[QO0○]索)$' })
        $existing=@($field | Where-Object { (WxContactKey $_.text) -ceq $contact })
        if ($labels.Count -eq 1 -and -not $existing) {
            WxVisualClick (($labels[0].left+$labels[0].right)/2) $labels[0].y
            Start-Sleep -Milliseconds 200
            WxRequireWindow
            if (-not [EspaWindow]::TypeText($contact)) { throw '微信未接受联系人搜索词。' }
        } elseif ($existing.Count -eq 1 -and -not $labels) {
            WxVisualClick (($existing[0].left+$existing[0].right)/2) $existing[0].y
        } else { throw '未识别到空的微信搜索框或当前目标的搜索词，已保留已有内容。' }
        for($i=0;$i -lt 12 -and -not $panel;$i++){Start-Sleep -Milliseconds 150; $panel=WxSearchPanel}
    }
    if (-not $panel) { throw '微信本地搜索结果未显示。' }
    Start-Sleep -Milliseconds 350
    $x=$panel.left+12; $y=$panel.top+5; $w=$panel.right-$x-12; $h=$panel.bottom-$y-6
    for ($i=0;$i -lt 6;$i++) {
        $matches=@(WxResultInPanel @(WxReadRegion $x $y $w $h -Contact $contact) $panel $contact)
        if ($matches.Count -or $i -eq 5) { break }
        Start-Sleep -Milliseconds 160
    }
    if ($matches.Count -ne 1) { throw '微信搜索中没有唯一且可读的精确联系人结果。' }
    $hit=$matches[0]
    # Re-read the label immediately before clicking in case the search results moved.
    $verify=@(WxResultInPanel @(WxReadRegion $x $y $w $h -Contact $contact) $panel $contact)
    if ($verify.Count -ne 1 -or [Math]::Abs($verify[0].y-$hit.y) -gt 3 -or [Math]::Abs($verify[0].left-$hit.left) -gt 3) {
        throw '微信搜索结果已变化，请重新核对。'
    }
    WxVisualClick (($hit.left+$hit.right)/2) $hit.y
    Start-Sleep -Milliseconds 350
    if (WxSearchPanel) { throw '微信没有打开选定的目标聊天。' }
    return $panel.right
}
function WxCheckTitle([string]$contact,[double]$edge) {
    WxRequireWindow
    if (WxSearchPanel) { throw '微信搜索弹层仍然打开。' }
    $header=@(WxReadRegion ($edge+2) 8 ([Math]::Min(420,$view.w-$edge-130)) 80 -Contact $contact)
    $titles=@($header | Where-Object {
        (WxContactKey $_.text) -ceq (WxContactKey $contact) -and $_.left -lt $edge+48
    })
    if ($titles.Count -ne 1) { throw '无法核对聊天标题与目标名称。' }
    if ($header | Where-Object { [Math]::Abs($_.y-$titles[0].y) -lt 8 -and (WxGlyphs $_.text) -match '^[（(]\d+[）)]$' }) {
        throw '当前聊天显示群成员数量，请使用唯一联系人备注。'
    }
}
function WxComposeArea([double]$edge) {
    $top=120; $left=$edge+12
    $b=WxCapture $left $top ($view.w-$left-32) ($view.h-$top-89)
    try { $offset=[WxImage]::Divider($b,[int](3*$view.scale)) } finally {$b.Dispose()}
    if ($offset -lt 0) { throw '未识别出输入区分隔线。' }
    $divider=$top+$offset/$view.scale; $y=$divider+4
    if ($view.h-$y-65 -lt 28) { throw '输入区太小，无法核对草稿。' }
    @{x=$edge+4;y=$y;w=$view.w-$edge-22;h=$view.h-$y-66;divider=$divider}
}
function WxDraftBlank($area) {
    for ($i=0;$i -lt 4;$i++) {
        $b=WxCapture $area.x $area.y $area.w $area.h
        try { if ([WxImage]::Blank($b,$view.scale)) { return $true } } finally { $b.Dispose() }
        Start-Sleep -Milliseconds 230
    }
    $lines=@(WxReadRegion $area.x $area.y $area.w $area.h -Ink)
    if ($lines.Count -ne 1 -or (WxGlyphs $lines[0].text) -cne '长按鼠标语音输入') { return $false }
    # A user can type the same text as the placeholder. Only the disabled Send button distinguishes it.
    $button=WxSendLabel
    $label=WxCapture ($button.left-3) ($button.y-8) ($button.right-$button.left+6) 16
    try { return [WxImage]::DisabledSend($label) } finally { $label.Dispose() }
}
function WxSendLabel {
    $labels=@(WxReadRegion ($view.w-76) ($view.h-54) 48 36 -Ink | Where-Object { (WxGlyphs $_.text) -in '发送','傳送','Send' })
    if ($labels.Count -eq 0) {
        # The enabled button uses white glyphs on green. Thin the antialiased edges for Windows OCR.
        $labels=@(WxReadRegion ($view.w-74) ($view.h-50) 44 26 -Ink -Threshold 120 -OcrScale 1.5 | Where-Object { (WxGlyphs $_.text) -in '发送','傳送','Send' })
    }
    if ($labels.Count -ne 1) { throw '无法核对微信发送按钮。' }
    return $labels[0]
}
function WxBodyMatches($area,[string]$text,[switch]$Paste) {
    WxVisualClick ($area.x+32) ($area.y+16)
    return WxVerifyEditor $text -Paste:$Paste
}
function WxMessageMatches($lines,[string]$text) {
    # Chinese OCR splits glyphs into words and returns a full-width colon for ASCII timestamps.
    $seen=WxGlyphs (($lines | ForEach-Object text) -join '')
    return $seen.Replace([char]0xff1a,[char]0x3a) -ceq (WxGlyphs $text).Replace([char]0xff1a,[char]0x3a)
}
function WxSentMatches($area,[string]$text) {
    $x=$area.x; $y=[Math]::Max(95,$area.divider-330); $w=$view.w-$x-6; $h=$area.divider-$y-3
    $b=WxCapture $x $y $w $h
    try { $boxes=@([WxImage]::Outgoing($b,$view.scale)) } finally { $b.Dispose() }
    $count=0
    foreach($box in $boxes) {
        $bx=$x+$box.Left/$view.scale+3; $by=$y+$box.Top/$view.scale+2
        $bw=$box.Width/$view.scale-7; $bh=$box.Height/$view.scale-4
        $lines=@(WxReadRegion $bx $by $bw $bh -Ink)
        if ($lines.Count -and (WxMessageMatches $lines $text)) { $count++ }
    }
    return $count
}
function WxLatestBubble($area) {
    $x=$area.x; $y=[Math]::Max(95,$area.divider-330)
    $bmp=WxCapture $x $y ($view.w-$x-6) ($area.divider-$y-3)
    try {
        $box=[WxImage]::Outgoing($bmp,$view.scale) | Sort-Object Bottom -Descending | Select-Object -First 1
        if (-not $box) { return }
        $crop=$bmp.Clone($box,$bmp.PixelFormat)
        $stream=[IO.MemoryStream]::new(); $hash=[Security.Cryptography.SHA256]::Create()
        try {
            $crop.Save($stream,[Drawing.Imaging.ImageFormat]::Png)
            $stream.Position=0
            return @{ fingerprint=[Convert]::ToBase64String($hash.ComputeHash($stream))
                x=$x+$box.Left/$view.scale+6; y=$y+$box.Bottom/$view.scale-8 }
        } finally { $hash.Dispose(); $stream.Dispose(); $crop.Dispose() }
    } finally { $bmp.Dispose() }
}
function WxCheckPictureDraft($area,$picture) {
    WxVisualClick ($area.x+[Math]::Min(234,$area.w-12)) ($area.y+30)
    $clip=[WeChatClipboard]::new($mainHandle)
    try {
        WxKeys '^a'; WxKeys '^c'
        return $clip.MatchesPicture($picture)
    } finally {
        try { if ([EspaWindow]::GetForegroundWindow() -eq $mainHandle) { WxKeys '{RIGHT}' } }
        finally { $clip.Dispose() }
    }
}
function WxPictureBubble($area,$picture) {
    $x=[Math]::Max($area.x,$view.w-410); $y=[Math]::Max(95,$area.divider-410)
    $capture=WxCapture $x $y ($view.w-$x-4) ($area.divider-$y-3)
    try {
        $p=[WxImage]::PicturePoint($capture,$picture,$view.scale)
        if (-not $p.IsEmpty) { return @{x=$x+$p.X;y=$y+$p.Y} }
    } finally { $capture.Dispose() }
}
function Invoke-WxPicture($area,$edge,$contact,$encoded,[switch]$Prepared) {
    $bytes=[Convert]::FromBase64String($encoded)
    if ($bytes.Length -gt 112000) { throw '图片超过 ESPA 附件大小限制。' }
    $stream=[IO.MemoryStream]::new($bytes)
    $picture=$null
    try {
        $picture=[Drawing.Image]::FromStream($stream)
        if ($picture.RawFormat.Guid -ne [Drawing.Imaging.ImageFormat]::Jpeg.Guid -or [Math]::Max($picture.Width,$picture.Height) -gt 2048) { throw '请选择 ESPA 对话中的 JPEG 图片。' }
        $bmp=[IO.MemoryStream]::new()
        try {
            $picture.Save($bmp,[Drawing.Imaging.ImageFormat]::Bmp)
            $dib=[byte[]]::new($bmp.Length-14)
            [Array]::Copy($bmp.ToArray(),14,$dib,0,$dib.Length)
        } finally { $bmp.Dispose() }
        WxCheckTitle $contact $edge
        $before=WxPictureBubble $area $picture
        if ($before -and -not (WxCopyBubbleMatches $before '' $picture)) { $before=$null }
        if (-not $Prepared) {
            WxVisualClick ($area.x+32) ($area.y+16)
            $clip=[WeChatClipboard]::new($mainHandle)
            try {
                WxRequireWindow
                $clip.StageDib($dib)
                WxKeys '^v'
                Start-Sleep -Milliseconds 350
            } finally { $clip.Dispose() }
        }
        if (-not (WxCheckPictureDraft $area $picture)) { throw '微信图片草稿与确认的附件不一致，已停止。' }
        WxCheckTitle $contact $edge
        $button=WxSendLabel
        try {
            WxVisualClick (($button.left+$button.right)/2) $button.y
            WxSubmitted $deliveryIndex
            if (WxWaitReceipt {
                WxCheckTitle $contact $edge
                if (-not (WxDraftBlank $area)) {return $false}
                $bubble=WxPictureBubble $area $picture
                if (-not $bubble -or ($before -and $before.x -eq $bubble.x -and $before.y -eq $bubble.y)) {return $false}
                return (WxCopyBubbleMatches $bubble '' $picture)
            }) {
                WxCheckTitle $contact $edge
                return @{ok=$true;verified=$true;message=('已在微信「'+$contact+'」核对新增的本方图片（'+$picture.Width+' × '+$picture.Height+'）。')}
            }
        } catch {}
        return @{ok=$false;message='已尝试发送图片，请在对应聊天核对，避免重发。'}
    } finally {
        if ($picture) { $picture.Dispose() }
        $stream.Dispose()
    }
}
function WxCopyBubbleMatches($bubble,[string]$text,$picture=$null,[string]$filePath) {
    WxRequireWindow
    $px=$view.x+[int]($bubble.x*$view.scale); $py=$view.y+[int]($bubble.y*$view.scale)
    if (-not (WxOwnedPoint $px $py) -or -not [EspaWindow]::SetCursorPos($px,$py)) { return $false }
    $clip=[WeChatClipboard]::new($mainHandle)
    $copyPopup=[IntPtr]::Zero
    try {
        [EspaWindow]::mouse_event(24,0,0,0,[UIntPtr]::Zero)
        Start-Sleep -Milliseconds 200
        $copyPopup=[WxDpi]::CopyMenu($mainHandle,$px,$py)
        if ($copyPopup -eq [IntPtr]::Zero) { return $false }
        $rect=New-Object WxDpi+Rect
        if (-not [WxDpi]::GetWindowRect($copyPopup,[ref]$rect)) { return $false }
        # The Qt popup includes a transparent shadow in its native window rectangle.
        $x=($rect.left-$view.x)/$view.scale+12; $y=($rect.top-$view.y)/$view.scale+12
        $w=($rect.right-$rect.left)/$view.scale-24; $h=($rect.bottom-$rect.top)/$view.scale-24
        $labels=@(WxReadRegion $x $y $w $h | Where-Object { (WxGlyphs $_.text) -cin '复制','複製','Copy' })
        # Some Qt menus merge the first label with the shadow at high DPI.
        if ($labels.Count -eq 0 -and $picture -and $w -gt 70 -and $h -gt 60) {
            $labels=@(WxReadRegion ($x+40) ($y+12) ([Math]::Min(110,$w-50)) 45 -OcrScale 1.5 |
                Where-Object { (WxGlyphs $_.text) -cin '复制','複製','Copy' })
        }
        if ($labels.Count -ne 1) { return $false }
        $mx=($labels[0].left+$labels[0].right)/2; $my=$labels[0].y
        $pt=New-Object EspaWindow+Point
        $pt.X=$view.x+[int]($mx*$view.scale); $pt.Y=$view.y+[int]($my*$view.scale)
        if ([EspaWindow]::GetAncestor([EspaWindow]::WindowFromPoint($pt),2) -ne $copyPopup) { return $false }
        WxVisualClick $mx $my
        if ($filePath) { return $clip.MatchesFile($filePath) }
        if ($picture) { return $clip.MatchesPicture($picture) }
        return $clip.MatchesCopy($text)
    } finally {
        try {
            if ($copyPopup -ne [IntPtr]::Zero -and [WxDpi]::CopyMenu($mainHandle,$px,$py) -eq $copyPopup) { WxKeys '{ESC}' }
        } finally { $clip.Dispose() }
    }
}
function Invoke-WxVisual($request,[string]$revision) {
    $view=WxVisionContext
    $contact=[string]$request.args.contact; $text=[string]$request.args.text
    $picture=$request.name -eq 'wechat_send_image'
    if ($request.preview -or $request.name -eq 'wechat_find_contact') {
        $edge=WxVisualSelect $contact
        WxCheckTitle $contact $edge
        $draft='empty'
        $message='已核对微信聊天「'+$contact+'」。'
        if ($request.preview) {
            $area=WxComposeArea $edge
            if (-not (WxDraftBlank $area)) {
                if ($picture) {
                    $data=[IO.MemoryStream]::new([Convert]::FromBase64String($request.image))
                    try {
                        $expected=[Drawing.Bitmap]::new($data)
                        try {
                            if (-not (WxCheckPictureDraft $area $expected)) { throw '目标聊天已有其他草稿，已保留。' }
                        } finally { $expected.Dispose() }
                    } finally { $data.Dispose() }
                } else {
                    if (-not $request.resumeDraft -or -not (WxBodyMatches $area $text)) { throw '目标聊天的输入区已有内容或无法确认空白。已保留原草稿。' }
                    if ((WxSentMatches $area $text) -ne 0) { throw '聊天中已显示同文消息，请先核对。' }
                }
                $draft='prepared'
                $message+=[Environment]::NewLine+'确认后将继续发送已核对的现有草稿。'
            }
            $null=WxSendLabel
        }
        return @{ ok=$true;message=$message;revision=($revision+'|'+$edge+'|'+$view.w+'|'+$view.h+'|'+$draft) }
    }
    $parts=([string]$request.reviewed).Split('|')
    if ($parts.Length -ne 5 -or $parts[0] -cne $revision -or $parts[2] -ne [string]$view.w -or $parts[3] -ne [string]$view.h -or $parts[4] -notin 'empty','prepared') { throw '确认后的微信窗口已变化。' }
    $edge=[double]::Parse($parts[1],[Globalization.CultureInfo]::InvariantCulture)
    WxCheckTitle $contact $edge
    $area=WxComposeArea $edge; $null=WxSendLabel
    if ($picture) {
        if ($parts[4] -ceq 'empty' -and -not (WxDraftBlank $area)) { throw '目标聊天已有草稿，已停止。' }
        return Invoke-WxPicture $area $edge $contact $request.image -Prepared:($parts[4] -ceq 'prepared')
    }
    $copyRequired=$text.Length -gt 80 -or $text -match 'https?://|[\r\n]'
    $before=if ($copyRequired -and $parts[4] -ceq 'empty') { 0 } else { WxSentMatches $area $text }
    $previousBubble=WxLatestBubble $area
    if ($parts[4] -ceq 'prepared') {
        if (-not $request.resumeDraft -or $before -ne 0) { throw '这次草稿已无法安全续发，请检查对应聊天。' }
    } else {
        if (-not (WxDraftBlank $area)) { throw '目标聊天已有草稿，已停止。' }
        WxCheckTitle $contact $edge
    }
    if (-not (WxBodyMatches $area $text -Paste:($parts[4] -ceq 'empty'))) { throw '微信输入框回读与确认正文不一致，已保留草稿，未发送。' }
    WxCheckTitle $contact $edge
    $btn=WxSendLabel
    try {
        WxVisualClick (($btn.left+$btn.right)/2) $btn.y
        WxSubmitted $deliveryIndex
        if (WxWaitReceipt {
            WxCheckTitle $contact $edge
            if (-not (WxDraftBlank $area)) { return $false }
            $verified=-not $copyRequired -and (WxSentMatches $area $text) -gt $before
            if (-not $verified) {
                $latest=WxLatestBubble $area
                if (-not $latest -or $latest.fingerprint -ceq $previousBubble.fingerprint) { return $false }
                $verified=WxCopyBubbleMatches $latest $text
            }
            return $verified
        }) {
            WxCheckTitle $contact $edge
            return @{ok=$true;verified=$true;message=('已在微信「'+$contact+'」核对新增的本方消息：'+$text)}
        }
    } catch {}
    return @{ok=$false;message='已尝试发送，但未取得准确的聊天回显。请先核对该聊天，避免重发。'}
}

function WxFileSizeMatches([string]$label,[long]$bytes) {
    $size=(WxGlyphs ($label.Normalize([Text.NormalizationForm]::FormKC)))
    if ($size -notmatch '^(\d+(?:\.\d+)?)(B|[KM](?:I?B)?)$') { return $false }
    $number=$Matches[1]; $unit=$Matches[2]
    $value=[double]::Parse($number,[Globalization.CultureInfo]::InvariantCulture)
    if ($unit -eq 'B') { return $value -eq $bytes }
    $divisor=if ($unit -like 'K*') { 1024 } else { 1048576 }
    $digits=if ($number.Contains('.')) { $number.Split('.')[1].Length } else { 0 }
    return [Math]::Abs($value-$bytes/$divisor) -le 0.5*[Math]::Pow(10,-$digits)
}
function WxFileCards($area,[string]$name,[long]$bytes) {
    $left=[Math]::Max($area.x,$view.w-407)
    $top=[Math]::Max(95,$area.divider-300)
    $lines=@(WxReadRegion $left $top ($view.w-$left-24) ($area.divider-$top-2))
    $expected=WxGlyphs $name
    foreach ($size in $lines) {
        if ($size.left -lt $view.w-395 -or -not (WxFileSizeMatches $size.text $bytes)) { continue }
        # WeChat places up to two filename lines above the size. The app icon has its own column.
        $title=@($lines | Where-Object { $_.y -lt $size.y-5 -and $_.y -gt $size.y-68 -and
            [Math]::Abs($_.left-$size.left) -lt 10 } | Sort-Object y)
        if ($title.Count -lt 1 -or $title.Count -gt 2) { continue }
        $visible=WxGlyphs (($title | ForEach-Object text) -join '')
        $truncated=$visible -cne $expected
        if ($truncated) {
            $ends=[regex]::Split($visible,'…+|\.{2,}')
            if ($ends.Length -ne 2) { continue }
            $visibleLength=$ends[0].Length+$ends[1].Length
            if ($visibleLength -eq 0 -or $visibleLength -ge $expected.Length -or
                -not $expected.StartsWith($ends[0],[StringComparison]::Ordinal) -or
                -not $expected.EndsWith($ends[1],[StringComparison]::Ordinal)) { continue }
        }
        [pscustomobject]@{left=$size.left;x=$size.left+12;y=$title[-1].y;sizeY=$size.y;truncated=$truncated}
    }
}
function Invoke-WxFile($area,$edge,$contact,$attachment) {
    $name=[string]$attachment.name
    if (-not $name -or [IO.Path]::GetFileName($name) -cne $name -or $name.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0) {
        throw '文件名无效。'
    }
    $bytes=[Convert]::FromBase64String([string]$attachment.contentBase64)
    if ($bytes.Length -gt 4MB) { throw '文件超过 4 MiB。' }
    $dir=[IO.Directory]::CreateDirectory([IO.Path]::Combine([IO.Path]::GetTempPath(),'espa-wx-'+[guid]::NewGuid().ToString('N')))
    $path=[IO.Path]::Combine($dir.FullName,$name)
    $submitted=$false
    try {
        [IO.File]::WriteAllBytes($path,$bytes)
        WxCheckTitle $contact $edge
        if (-not (WxDraftBlank $area)) { throw '输入区已有草稿，文件尚未发送。' }
        WxVisualClick ($area.x+30) ($area.y+20)
        $clip=[WeChatClipboard]::new($mainHandle)
        try {
            WxRequireWindow
            $clip.StageFile($path)
            WxKeys '^v'
            Start-Sleep -Milliseconds 450
            WxCheckTitle $contact $edge
            WxKeys '^a'; WxKeys '^c'
            if (-not $clip.MatchesFile($path)) { throw '未能核对微信草稿中的原文件，尚未点击发送。' }
            WxKeys '{RIGHT}'
        } finally { $clip.Dispose() }
        WxCheckTitle $contact $edge
        $before=@(WxFileCards $area $name $bytes.Length)
        $bottom=$area.divider-95
        $priorAtBottom=@($before | Where-Object { $_.sizeY -ge $bottom }).Count
        $button=WxSendLabel
        $submitted=$true
        WxVisualClick (($button.left+$button.right)/2) $button.y
        WxSubmitted $deliveryIndex
        if (WxWaitReceipt {
            WxCheckTitle $contact $edge
            if (-not (WxDraftBlank $area)) { return $false }
            $hits=@(WxFileCards $area $name $bytes.Length)
            $latest=$hits | Sort-Object sizeY -Descending | Select-Object -First 1
            if (-not $latest -or $latest.sizeY -lt $bottom -or ($priorAtBottom -and $hits.Count -le $before.Count)) { return $false }
            $status=WxCapture ($latest.left-54) ($latest.y-16) 38 75
            try { if ([WxImage]::HasRedIndicator($status)) { return $false } } finally { $status.Dispose() }
            if ($latest.truncated) { return (WxCopyBubbleMatches $latest '' -filePath $path) }
            return $true
        }) {
            return @{ok=$true;verified=$true;message=('已核对新增文件卡片的名称和大小：'+$name)}
        }
        throw '文件回显尚未核实。'
    } catch {
        if ($submitted) { return @{ok=$false;message=('已尝试发送文件「'+$name+'」，请先查看对应聊天，避免重发。')} }
        return @{ok=$false;submitted=$false;message=$_.Exception.Message}
    } finally {
        # Cleanup cannot change a post-click result into a retryable pre-click failure.
        try {
            if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
            if ($dir.Exists) { $dir.Delete($false) }
        } catch [IO.IOException] { }

    }
}

function Invoke-WxDelivery($request,[string]$revision) {
    $view=WxVisionContext
    $contact=[string]$request.args.contact
    $edge=WxVisualSelect $contact
    WxCheckTitle $contact $edge
    $area=WxComposeArea $edge
    $items=@(
        if ($request.args.text) { @{type='文字';name='wechat_send_message'} }
        if ($request.image) { @{type='图片';name='wechat_send_image'} }
        foreach ($f in $request.files) { @{type=('文件 '+$f.name);file=$f} }
    )
    $done=@()
    foreach ($item in $items) {
        $deliveryIndex=$done.Count
        try {
            WxCheckTitle $contact $edge
            $ready=($revision+'|'+$edge+'|'+$view.w+'|'+$view.h+'|empty')
            if (-not (WxDraftBlank $area)) {
                if ($done.Count -or $item.file -or -not $request.resumeDraft) { throw '目标聊天已有草稿，已保留。' }
                $check=@{name=$item.name;args=$request.args;image=$request.image;preview=$true;resumeDraft=$true}
                $prepared=Invoke-WxVisual $check $revision
                if (-not $prepared.ok) { throw '原草稿未能核实。' }
                $ready=$prepared.revision
            }
            if ($item.file) {
                $result=Invoke-WxFile $area $edge $contact $item.file
            } else {
                $part=@{name=$item.name;args=$request.args;image=$request.image;reviewed=$ready;resumeDraft=$request.resumeDraft}
                $result=Invoke-WxVisual $part $revision
            }
        } catch { $result=@{ok=$false;submitted=$false;message=$_.Exception.Message} }
        if (-not $result.ok -or -not $result.verified) {
            $lead=if ($done.Count) { '已核对：'+($done -join '、')+'。' } else { '' }
            return @{ok=$false;submitted=($done.Count -gt 0 -or $result.submitted -ne $false);
                partial=($done.Count -gt 0 -and $result.submitted -eq $false);
                message=($lead+$item.type+'：'+$result.message+' 后续内容已停止。')}
        }
        $done+=$item.type
    }
    return @{ok=$true;verified=$true;message=('已在微信「'+$contact+'」核对新增的'+($done -join '、')+'。')}
}
