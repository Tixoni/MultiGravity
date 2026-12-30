#requires -version 5.1
# MultiGravity: лаунчер нескольких аккаунтов Antigravity поверх pgrav (ParaGravity).
# Статусы читаются напрямую (папки профилей + процессы), pgrav вызывается только для действий.
param([string]$Snapshot, [string]$SnapshotView, [switch]$Restart)

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Drawing, Microsoft.VisualBasic

$WindowTitle = 'MultiGravity'
$script:AppVersion = '1.2.2'
$script:UpdateRepo = 'Tixoni/MultiGravity'

# --- один экземпляр ---------------------------------------------------------
if (-not $Snapshot) {
    $created = $false
    $tries = if ($Restart) { 35 } else { 1 }
    for ($t = 0; $t -lt $tries; $t++) {
        $m = New-Object System.Threading.Mutex($true, 'Local\MultiGravity', [ref]$created)
        if ($created) { $script:Mutex = $m; break }
        try { $m.Dispose() } catch {}
        if ($t + 1 -lt $tries) { Start-Sleep -Milliseconds 150 }
    }
    if (-not $created) {
        try { [Microsoft.VisualBasic.Interaction]::AppActivate($WindowTitle) } catch {}
        return
    }
}

# --- пути ---------------------------------------------------------------------
$script:ProfilesDir = $env:PARAGRAVITY_PROFILES_DIR
if (-not $script:ProfilesDir) { $script:ProfilesDir = $env:AGY_PROFILES_DIR }
if (-not $script:ProfilesDir) { $script:ProfilesDir = Join-Path $env:USERPROFILE '.antigravity-profiles' }
$script:ProfilesDir = [IO.Path]::GetFullPath($script:ProfilesDir)

$script:AgyExe = $env:ANTIGRAVITY_BIN
if (-not $script:AgyExe) { $script:AgyExe = Join-Path $env:LOCALAPPDATA 'Programs\Antigravity\Antigravity.exe' }

$script:CodexProfilesDir = Join-Path $env:USERPROFILE '.codex-profiles'
$script:CodexUserDataRoot = Join-Path $env:LOCALAPPDATA 'MultiGravity\codex-userdata'

# pgrav: сначала версия из комплекта (vendor\paragravity), затем установленная отдельно
$script:Pgrav = Join-Path $PSScriptRoot 'vendor\paragravity\pgrav.cmd'
if (-not (Test-Path $script:Pgrav)) {
    $pgravCmd = Get-Command pgrav -ErrorAction SilentlyContinue
    if ($pgravCmd) { $script:Pgrav = $pgravCmd.Source } else { $script:Pgrav = Join-Path $env:USERPROFILE '.paragravity\bin\pgrav.cmd' }
}

$script:TempDir = Join-Path $env:TEMP 'multigravity'
New-Item -ItemType Directory -Force $script:TempDir | Out-Null

# кеш почты, тарифа и лимитов: лимиты отдаёт только запущенный аккаунт
$script:CacheFile = Join-Path $env:LOCALAPPDATA 'MultiGravity\cache.json'

# статистика считается stats.py по локальной истории разговоров
$script:StatsPy = Join-Path $PSScriptRoot 'stats.py'
$pythonCmd = Get-Command python -ErrorAction SilentlyContinue
$script:Python = if ($pythonCmd) { $pythonCmd.Source } else { 'python' }

# --- состояние ----------------------------------------------------------------
$script:Profiles    = @()
$script:Running     = @{}      # имя профиля -> pid
$script:MainPids    = @()
$script:Pending     = @{}      # id -> @{ State = 'starting'|'stopping'; Since = [datetime] }
$script:Info        = @{}      # id -> { Email; Name; Plan; Groups; At } из GetUserStatus
$script:LsByKey     = @{}      # id -> { Pid; Csrf } запущенного language server
$script:LsPorts     = @{}      # pid language server -> HTTP-порт
$script:QuotaPS     = $null
$script:QuotaAsync  = $null
$script:QuotaAt     = [datetime]::MinValue
$script:CodexQuotaPS    = $null
$script:CodexQuotaAsync = $null
$script:CodexQuotaAt    = [datetime]::MinValue
$script:CodexQuotaLive  = @{}
$script:ModelLabels = @{}      # MODEL_* -> «Gemini 3.8 Flash (High)», из GetUserStatus
$script:StatsData   = @{}      # id -> результат stats.py
$script:StatsKey    = $null
$script:StatsPeriod = 'all'
$script:StatsLoading = $false
$script:StatsError  = ''
$script:StatsSelectedDay = $null
$script:StatsDayContext  = $null
$script:Jobs        = New-Object System.Collections.ArrayList
$script:StatusPS    = $null
$script:StatusAsync = $null
$script:LastSig     = ''
$script:Tick        = 0
$script:ToastUntil  = $null
$script:MenuTarget  = $null
$script:ActiveMenu  = $null
$script:DialogAction = $null
$script:SettingsTarget = $null
$script:SettingsTags = @()
$script:SettingsColor = ''
$script:SettingsDefaultColor = ''
$script:SettingsInitial = ''
$script:SettingsBadgeColors = @{}
$script:SettingsSelectedTag = ''
$script:Order       = @()      # порядок аккаунтов в списке (id)
$script:Badges      = @{}      # id -> массив ярлыков
$script:BadgeColors = @{}      # tagName -> '#RRGGBB' (цвет ярлыка)
$script:Colors      = @{}      # id -> '#RRGGBB' (цвет иконки аккаунта)
$script:QuotaPrefs  = @{}      # id -> массив отображаемых полос лимитов
$script:Drag        = $null    # состояние перетаскивания карточки
$script:TagDrag     = $null    # состояние перетаскивания ярлыка
$script:RefreshAnim = @{
    main  = @{ Phase = 'idle'; StartedAt = $null; DoneUntil = $null }
    stats = @{ Phase = 'idle'; StartedAt = $null; DoneUntil = $null }
}
$script:DefaultQuotaIds = @('gemini-5h', '3p-5h')
$script:DefaultCodexQuotaIds = @('codex-5h', 'codex-weekly')
$script:Provider    = 'gemini' # 'gemini' | 'codex'
$script:EnabledServices = @('gemini', 'codex')
$script:SavedHeight = 0.0
$script:CodexBin    = ''       # пользовательский путь к Codex.exe (если задан вручную)
$script:CodexApp    = $null    # кеш обнаружения Codex Desktop (MSIX или .exe)
$script:CodexEnvs   = @()      # сохранённые окружения Codex (подключённые и созданные)
$script:CodexOrder  = @()      # порядок карточек во вкладке Codex
$script:CodexRunning = @{}     # codex:<id> -> pid
$script:CodexMainPids = @()    # pids основного Codex
$script:CodexRuntime = @()     # актуальный список окружений Codex (с почтой/планом)
$script:StatsProvider = 'gemini'
$script:ProfilesLoaded = $false
$script:CodexLoaded    = $false
$script:AutoCheckUpdates = $true
$script:UpdateCheckAt    = [datetime]::MinValue
$script:UpdatePS         = $null
$script:UpdateAsync      = $null
$script:UpdateManual     = $false
$script:UpdateInfo       = $null   # { Tag; Version; Name; Body; HtmlUrl; ZipUrl; PublishedAt }
$script:UpdateDismissed  = ''
$script:UpdateStatusText = ''
$script:UpdateStatusTone = 'muted' # muted | ok | accent | err
$script:UpdateApplyPS    = $null
$script:UpdateApplyAsync = $null
$script:UpdateApplying   = $false

$script:HubAccent = '#5AA9FA'
$script:AppSettingsDraftAccent = '#5AA9FA'
$HubThemePresets = @(
    @{ Name = 'Голубой';   Hex = '#5AA9FA' }
    @{ Name = 'Терракота'; Hex = '#E08161' }
    @{ Name = 'Изумруд';   Hex = '#22BC88' }
    @{ Name = 'Индиго';    Hex = '#ACB1F3' }
    @{ Name = 'Аметист';   Hex = '#8E59C5' }
    @{ Name = 'Янтарь';    Hex = '#EABA34' }
)
$script:Theme = [pscustomobject]@{
    Accent = '#5AA9FA'; Light = '#8BC3FC'; Sub = '#4882BC'; Dim = '#35587B'; Border = '#304D6A'; Tint = '#23303C'; Fg = '#141414'
}

$Palette = @('#5AA9FA', '#22BC88', '#EABA34', '#ACB1F3', '#8E59C5', '#E08161', '#19C58D', '#7DC0FF')

# --- XAML ---------------------------------------------------------------------
$WindowXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="__TITLE__" Width="495" Height="640" MinHeight="440"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        ResizeMode="CanMinimize" WindowStartupLocation="CenterScreen"
        FontFamily="Segoe UI Variable Text, Segoe UI" FontSize="13" Foreground="#D7D4CD"
        UseLayoutRounding="True" SnapsToDevicePixels="True">
  <Window.Resources>
    <FontFamily x:Key="Icons">Segoe Fluent Icons, Segoe MDL2 Assets</FontFamily>
    <SolidColorBrush x:Key="AccentBrush" Color="#5AA9FA"/>
    <SolidColorBrush x:Key="AccentFgBrush" Color="#141414"/>
    <SolidColorBrush x:Key="AccentTintBrush" Color="#23303C"/>
    <SolidColorBrush x:Key="AccentBorderBrush" Color="#304D6A"/>
    <SolidColorBrush x:Key="AccentSubBrush" Color="#4882BC"/>

    <Style x:Key="BtnBase" TargetType="Button">
      <Setter Property="Foreground" Value="#D7D4CD"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="BorderBrush" Value="Transparent"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Padding" Value="14,7"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Grid>
              <Border Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                      BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="8"/>
              <Border x:Name="Hv" Background="#FFFFFF" Opacity="0" CornerRadius="8"/>
              <ContentPresenter Margin="{TemplateBinding Padding}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Hv" Property="Opacity" Value="0.07"/></Trigger>
              <Trigger Property="IsPressed" Value="True"><Setter TargetName="Hv" Property="Opacity" Value="0.13"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.5"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="GhostBtn" TargetType="Button" BasedOn="{StaticResource BtnBase}"/>
    <Style x:Key="SoftBtn" TargetType="Button" BasedOn="{StaticResource BtnBase}">
      <Setter Property="Background" Value="#2A2925"/>
    </Style>
    <Style x:Key="PrimaryBtn" TargetType="Button" BasedOn="{StaticResource BtnBase}">
      <Setter Property="Background" Value="{DynamicResource AccentBrush}"/>
      <Setter Property="Foreground" Value="{DynamicResource AccentFgBrush}"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
    </Style>
    <Style x:Key="DangerBtn" TargetType="Button" BasedOn="{StaticResource BtnBase}">
      <Setter Property="Background" Value="#DD7A50"/>
      <Setter Property="Foreground" Value="#141414"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
    </Style>
    <Style x:Key="IconBtn" TargetType="Button" BasedOn="{StaticResource BtnBase}">
      <Setter Property="Width" Value="32"/>
      <Setter Property="Height" Value="32"/>
      <Setter Property="Padding" Value="0"/>
      <Setter Property="FontFamily" Value="{StaticResource Icons}"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="Foreground" Value="#A2A19C"/>
    </Style>

    <Style x:Key="Card" TargetType="Border">
      <Setter Property="Background" Value="#181816"/>
      <Setter Property="BorderBrush" Value="#292927"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="CornerRadius" Value="12"/>
      <Setter Property="Padding" Value="12,10"/>
      <Setter Property="Margin" Value="0,0,0,8"/>
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter Property="Background" Value="#21211F"/>
          <Setter Property="BorderBrush" Value="#3A3934"/>
        </Trigger>
      </Style.Triggers>
    </Style>

    <Style x:Key="DayBarCell" TargetType="Border">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="CornerRadius" Value="4"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter Property="Background" Value="#2A2925"/>
        </Trigger>
      </Style.Triggers>
    </Style>

    <Style x:Key="Input" TargetType="TextBox">
      <Setter Property="Foreground" Value="#D7D4CD"/>
      <Setter Property="CaretBrush" Value="#D7D4CD"/>
      <Setter Property="SelectionBrush" Value="{DynamicResource AccentBrush}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="TextBox">
            <Border x:Name="Bd" Background="#141414" BorderBrush="#292927" BorderThickness="1" CornerRadius="8" Padding="8,7">
              <ScrollViewer x:Name="PART_ContentHost" Focusable="False" HorizontalScrollBarVisibility="Hidden" VerticalScrollBarVisibility="Hidden"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Bd" Property="BorderBrush" Value="{DynamicResource AccentBrush}"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="Chip" TargetType="RadioButton">
      <Setter Property="Foreground" Value="#D7D4CD"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Margin" Value="0,0,6,6"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RadioButton">
            <Border x:Name="Bd" Background="#21211F" BorderBrush="#292927" BorderThickness="1" CornerRadius="8" Padding="11,6">
              <ContentPresenter/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="#2A2925"/></Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="Bd" Property="Background" Value="{DynamicResource AccentTintBrush}"/>
                <Setter TargetName="Bd" Property="BorderBrush" Value="{DynamicResource AccentBrush}"/>
                <Setter Property="Foreground" Value="#FFFFFF"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.4"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="ProviderTab" TargetType="RadioButton">
      <Setter Property="Foreground" Value="#A2A19C"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FontSize" Value="12.5"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RadioButton">
            <Border x:Name="Bd" Background="Transparent" BorderBrush="Transparent" BorderThickness="1" CornerRadius="7" Padding="11,5">
              <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                <Ellipse x:Name="Dot" Width="6" Height="6" Fill="{TemplateBinding Tag}" Opacity="0.45" Margin="0,0,6,0" VerticalAlignment="Center"/>
                <ContentPresenter VerticalAlignment="Center"/>
              </StackPanel>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="Bd" Property="Background" Value="#2A2925"/>
                <Setter Property="Foreground" Value="#D7D4CD"/>
              </Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="Bd" Property="Background" Value="#2A2925"/>
                <Setter TargetName="Bd" Property="BorderBrush" Value="{DynamicResource AccentBorderBrush}"/>
                <Setter TargetName="Dot" Property="Opacity" Value="1"/>
                <Setter Property="Foreground" Value="#FFFFFF"/>
                <Setter Property="FontWeight" Value="SemiBold"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="Switch" TargetType="CheckBox">
      <Setter Property="Foreground" Value="#D7D4CD"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="CheckBox">
            <StackPanel Orientation="Horizontal" Background="Transparent">
              <Border x:Name="Track" Width="34" Height="20" CornerRadius="10" Background="#292927">
                <Ellipse x:Name="Knob" Width="14" Height="14" Fill="#A2A19C" HorizontalAlignment="Left" Margin="3,0,0,0"/>
              </Border>
              <ContentPresenter x:Name="Cp" Margin="10,0,0,0" VerticalAlignment="Center"/>
            </StackPanel>
            <ControlTemplate.Triggers>
              <Trigger Property="Content" Value="{x:Null}">
                <Setter TargetName="Cp" Property="Visibility" Value="Collapsed"/>
              </Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="Track" Property="Background" Value="{DynamicResource AccentBrush}"/>
                <Setter TargetName="Knob" Property="Fill" Value="{DynamicResource AccentFgBrush}"/>
                <Setter TargetName="Knob" Property="HorizontalAlignment" Value="Right"/>
                <Setter TargetName="Knob" Property="Margin" Value="0,0,3,0"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="ServiceCheck" TargetType="CheckBox">
      <Setter Property="Foreground" Value="#A2A19C"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Margin" Value="0,0,8,4"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="CheckBox">
            <Border x:Name="Bd" Background="#181816" BorderBrush="#292927" BorderThickness="1" CornerRadius="8" Padding="9,5">
              <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                <Border x:Name="Box" Width="14" Height="14" CornerRadius="4" Background="#141414" BorderBrush="#5A5955" BorderThickness="1" Margin="0,0,7,0" VerticalAlignment="Center">
                  <TextBlock x:Name="Tick" Text="&#xE73E;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="9" FontWeight="Bold" Foreground="#141414" HorizontalAlignment="Center" VerticalAlignment="Center" Visibility="Collapsed"/>
                </Border>
                <ContentPresenter VerticalAlignment="Center"/>
              </StackPanel>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="Bd" Property="Background" Value="#21211F"/>
              </Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="Bd" Property="Background" Value="#21211F"/>
                <Setter TargetName="Bd" Property="BorderBrush" Value="{Binding Tag, RelativeSource={RelativeSource TemplatedParent}}"/>
                <Setter TargetName="Box" Property="Background" Value="{Binding Tag, RelativeSource={RelativeSource TemplatedParent}}"/>
                <Setter TargetName="Box" Property="BorderBrush" Value="{Binding Tag, RelativeSource={RelativeSource TemplatedParent}}"/>
                <Setter TargetName="Tick" Property="Visibility" Value="Visible"/>
                <Setter Property="Foreground" Value="#FFFFFF"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="MenuStyle" TargetType="ContextMenu">
      <Setter Property="OverridesDefaultStyle" Value="True"/>
      <Setter Property="FontFamily" Value="Segoe UI Variable Text, Segoe UI"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ContextMenu">
            <Border Background="#181816" BorderBrush="#292927" BorderThickness="1" CornerRadius="10" Padding="4">
              <StackPanel IsItemsHost="True"/>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="MenuItemStyle" TargetType="MenuItem">
      <Setter Property="OverridesDefaultStyle" Value="True"/>
      <Setter Property="Foreground" Value="#D7D4CD"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="MenuItem">
            <Border x:Name="Bd" Background="Transparent" CornerRadius="6" Padding="10,7" MinWidth="176">
              <StackPanel Orientation="Horizontal">
                <TextBlock Text="{Binding Tag, RelativeSource={RelativeSource TemplatedParent}}"
                           FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="13" Width="24" VerticalAlignment="Center"/>
                <ContentPresenter ContentSource="Header" VerticalAlignment="Center"/>
              </StackPanel>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsHighlighted" Value="True"><Setter TargetName="Bd" Property="Background" Value="#2A2925"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.4"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style TargetType="ToolTip">
      <Setter Property="Background" Value="#2A2925"/>
      <Setter Property="Foreground" Value="#D7D4CD"/>
      <Setter Property="BorderBrush" Value="#292927"/>
      <Setter Property="Padding" Value="8,4"/>
      <Setter Property="FontSize" Value="12"/>
    </Style>

    <Style TargetType="ScrollBar">
      <Setter Property="Width" Value="6"/>
      <Setter Property="MinWidth" Value="6"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ScrollBar">
            <Track x:Name="PART_Track" IsDirectionReversed="True">
              <Track.Thumb>
                <Thumb Cursor="Hand">
                  <Thumb.Template>
                    <ControlTemplate TargetType="Thumb"><Border Background="#2A2927" CornerRadius="3"/></ControlTemplate>
                  </Thumb.Template>
                </Thumb>
              </Track.Thumb>
            </Track>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
      <Style.Triggers>
        <Trigger Property="Orientation" Value="Horizontal">
          <Setter Property="Width" Value="Auto"/>
          <Setter Property="MinWidth" Value="0"/>
          <Setter Property="Height" Value="8"/>
          <Setter Property="MinHeight" Value="8"/>
          <Setter Property="Margin" Value="0,6,0,2"/>
          <Setter Property="Template">
            <Setter.Value>
              <ControlTemplate TargetType="ScrollBar">
                <Border Background="#21211F" CornerRadius="4">
                  <Track x:Name="PART_Track" IsDirectionReversed="False">
                    <Track.DecreaseRepeatButton>
                      <RepeatButton Command="ScrollBar.PageLeftCommand" Focusable="False" Opacity="0"/>
                    </Track.DecreaseRepeatButton>
                    <Track.IncreaseRepeatButton>
                      <RepeatButton Command="ScrollBar.PageRightCommand" Focusable="False" Opacity="0"/>
                    </Track.IncreaseRepeatButton>
                    <Track.Thumb>
                      <Thumb Cursor="Hand">
                        <Thumb.Template>
                          <ControlTemplate TargetType="Thumb">
                            <Border x:Name="Th" Background="{DynamicResource AccentTintBrush}" CornerRadius="4"/>
                            <ControlTemplate.Triggers>
                              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Th" Property="Background" Value="{DynamicResource AccentSubBrush}"/></Trigger>
                              <Trigger Property="IsDragging" Value="True"><Setter TargetName="Th" Property="Background" Value="{DynamicResource AccentBrush}"/></Trigger>
                            </ControlTemplate.Triggers>
                          </ControlTemplate>
                        </Thumb.Template>
                      </Thumb>
                    </Track.Thumb>
                  </Track>
                </Border>
              </ControlTemplate>
            </Setter.Value>
          </Setter>
        </Trigger>
      </Style.Triggers>
    </Style>
  </Window.Resources>

  <Grid Margin="16">
    <Border CornerRadius="16" Background="#141414">
      <Border.Effect><DropShadowEffect BlurRadius="22" ShadowDepth="0" Opacity="0.6" Color="#000000"/></Border.Effect>
    </Border>

    <Border x:Name="Root" CornerRadius="16" Background="#141414" BorderBrush="#2A2925" BorderThickness="1" ClipToBounds="True">
      <Grid>
        <Grid.RowDefinitions>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="*"/>
          <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <!-- Шапка -->
        <Grid x:Name="Header" Background="Transparent" Margin="16,14,10,10">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="Auto"/>
          </Grid.ColumnDefinitions>
          <Border Width="34" Height="34" CornerRadius="10" Background="#181816" BorderBrush="#2A2927" BorderThickness="1" VerticalAlignment="Center">
            <Image x:Name="Logo" Margin="6"/>
          </Border>
          <StackPanel Grid.Column="1" Margin="10,0,6,0" VerticalAlignment="Center">
            <TextBlock Text="MultiGravity" FontSize="15" FontWeight="SemiBold"/>
            <TextBlock x:Name="Subtitle" Text="Аккаунты" FontSize="12" Foreground="#A2A19C" Margin="0,1,0,0" TextTrimming="CharacterEllipsis"/>
          </StackPanel>
          <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center">
            <Button x:Name="BtnMin" Style="{StaticResource IconBtn}" Content="&#xE921;" ToolTip="Свернуть"/>
            <Button x:Name="BtnClose" Style="{StaticResource IconBtn}" Content="&#xE8BB;" ToolTip="Закрыть"/>
          </StackPanel>
        </Grid>

        <!-- Панель переключения сервисов и баннер обновлений -->
        <StackPanel Grid.Row="1">
          <Border x:Name="ProviderBar" Margin="14,0,14,8">
            <Border x:Name="ProviderSwitch" CornerRadius="10" Background="#181816" BorderBrush="#292927" BorderThickness="1" Padding="3" HorizontalAlignment="Left">
              <WrapPanel Orientation="Horizontal">
                <RadioButton x:Name="TabGemini" GroupName="provider" Style="{StaticResource ProviderTab}" Content="Gemini" IsChecked="True" Margin="0,0,2,0" ToolTip="Аккаунты Antigravity / Gemini (Ctrl+1)">
                  <RadioButton.Tag><SolidColorBrush Color="#5AA9FA"/></RadioButton.Tag>
                </RadioButton>
                <RadioButton x:Name="TabCodex" GroupName="provider" Style="{StaticResource ProviderTab}" Content="Codex" ToolTip="Окружения Codex Desktop (Ctrl+2)">
                  <RadioButton.Tag><SolidColorBrush Color="#22BC88"/></RadioButton.Tag>
                </RadioButton>
              </WrapPanel>
            </Border>
          </Border>
          <Border x:Name="UpdateBanner" Visibility="Collapsed" Margin="14,0,14,8" CornerRadius="10"
                  Background="#181816" BorderBrush="{DynamicResource AccentBorderBrush}" BorderThickness="1" Padding="10,7">
            <Grid>
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="Auto"/>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
                <ColumnDefinition Width="Auto"/>
              </Grid.ColumnDefinitions>
              <TextBlock Text="&#xE896;" FontFamily="{StaticResource Icons}" FontSize="13" Foreground="{DynamicResource AccentBrush}" VerticalAlignment="Center" Margin="0,0,9,0"/>
              <StackPanel Grid.Column="1" VerticalAlignment="Center" Margin="0,0,8,0">
                <TextBlock x:Name="UpdateBannerTitle" Text="Доступно обновление" FontSize="12.5" FontWeight="SemiBold" Foreground="#FFFFFF" TextTrimming="CharacterEllipsis"/>
                <TextBlock x:Name="UpdateBannerSub" Text="" FontSize="11" Foreground="#A2A19C" TextTrimming="CharacterEllipsis"/>
              </StackPanel>
              <Button x:Name="UpdateBannerBtn" Grid.Column="2" Style="{StaticResource PrimaryBtn}" Content="Обновить" Padding="10,4" FontSize="12" VerticalAlignment="Center"/>
              <Button x:Name="UpdateBannerClose" Grid.Column="3" Style="{StaticResource IconBtn}" Width="24" Height="24" FontSize="10" Content="&#xE8BB;" Margin="4,0,0,0" ToolTip="Скрыть до следующего запуска"/>
            </Grid>
          </Border>
        </StackPanel>

        <!-- Полоса прогресса обновления (главный экран) -->
        <Border x:Name="MainProgressWrap" Grid.Row="2" Height="2" Margin="16,0,16,0" VerticalAlignment="Top"
                CornerRadius="1" Background="#181816" ClipToBounds="True" Visibility="Collapsed" Panel.ZIndex="10">
          <Border x:Name="MainProgressPill" Width="150" Height="2" CornerRadius="1" HorizontalAlignment="Left">
            <Border.RenderTransform>
              <TranslateTransform x:Name="MainProgressTrans" X="-160"/>
            </Border.RenderTransform>
          </Border>
        </Border>

        <!-- Список аккаунтов -->
        <ScrollViewer Grid.Row="2" Margin="14,4,8,0" Padding="0,0,6,0" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
          <StackPanel x:Name="List"/>
        </ScrollViewer>

        <!-- Низ -->
        <Border Grid.Row="3" BorderBrush="#232323" BorderThickness="0,1,0,0" Padding="14,10,10,14">
          <Grid>
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="Auto"/>
              <ColumnDefinition Width="*"/>
              <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>
            <Button x:Name="BtnNew" Style="{StaticResource SoftBtn}" ToolTip="Ctrl+N">
              <StackPanel Orientation="Horizontal">
                <TextBlock Text="&#xE710;" FontFamily="{StaticResource Icons}" FontSize="11" VerticalAlignment="Center" Margin="0,1,8,0"/>
                <TextBlock x:Name="BtnNewText" Text="Новый аккаунт"/>
              </StackPanel>
            </Button>
            <StackPanel Grid.Column="2" Orientation="Horizontal">
              <Button x:Name="BtnStatsAll" Style="{StaticResource IconBtn}" Content="&#xE9D2;" ToolTip="Общая статистика по всем аккаунтам"/>
              <Button x:Name="BtnStopAll" Style="{StaticResource IconBtn}" Content="&#xE7E8;" ToolTip="Закрыть все сессии"/>
              <Button x:Name="BtnDoctor" Style="{StaticResource IconBtn}" Content="&#xE90F;" ToolTip="Проверить и починить профили (pgrav doctor --fix)"/>
              <Button x:Name="BtnFolder" Style="{StaticResource IconBtn}" Content="&#xE8B7;" ToolTip="Папка профилей"/>
              <Button x:Name="BtnSettings" Style="{StaticResource IconBtn}" ToolTip="Настройки">
                <Grid Width="32" Height="32">
                  <TextBlock Text="&#xE713;" FontFamily="{StaticResource Icons}" FontSize="12" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                  <Ellipse x:Name="BtnSettingsDot" Width="6" Height="6" Fill="{DynamicResource AccentBrush}" HorizontalAlignment="Right" VerticalAlignment="Top" Margin="0,5,5,0" Visibility="Collapsed"/>
                </Grid>
              </Button>
              <Button x:Name="BtnRefresh" Style="{StaticResource IconBtn}" ToolTip="Обновить">
                <Grid Width="32" Height="32">
                  <Border x:Name="BtnRefreshRing" CornerRadius="8" Background="{DynamicResource AccentTintBrush}" BorderBrush="{DynamicResource AccentBrush}" BorderThickness="1" Opacity="0"/>
                  <TextBlock x:Name="BtnRefreshIcon" Text="&#xE72C;" FontFamily="{StaticResource Icons}" FontSize="12"
                             HorizontalAlignment="Center" VerticalAlignment="Center" RenderTransformOrigin="0.5,0.5">
                    <TextBlock.RenderTransform>
                      <TransformGroup>
                        <ScaleTransform x:Name="BtnRefreshScale" ScaleX="1" ScaleY="1"/>
                        <RotateTransform x:Name="BtnRefreshRot" Angle="0"/>
                      </TransformGroup>
                    </TextBlock.RenderTransform>
                  </TextBlock>
                </Grid>
              </Button>
            </StackPanel>
          </Grid>
        </Border>

        <!-- Уведомление -->
        <Border x:Name="Toast" Grid.RowSpan="4" VerticalAlignment="Bottom" HorizontalAlignment="Center" Margin="16,0,16,64"
                Background="#292927" BorderBrush="#292927" BorderThickness="1" CornerRadius="10" Padding="12,8" Visibility="Collapsed">
          <TextBlock x:Name="ToastText" TextWrapping="Wrap" MaxWidth="360" FontSize="12.5"/>
        </Border>

        <!-- Статистика аккаунта -->
        <Border x:Name="StatsOverlay" Grid.RowSpan="4" Background="#141414" CornerRadius="16" Visibility="Collapsed">
          <Grid Margin="16,14,8,12">
            <Grid.RowDefinitions>
              <RowDefinition Height="Auto"/>
              <RowDefinition Height="Auto"/>
              <RowDefinition Height="*"/>
            </Grid.RowDefinitions>
            <Grid x:Name="StatsHeader" Background="Transparent">
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="Auto"/>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
              </Grid.ColumnDefinitions>
              <Button x:Name="StatsBack" Style="{StaticResource IconBtn}" Content="&#xE72B;" ToolTip="Назад (Esc)" VerticalAlignment="Top"/>
              <StackPanel Grid.Column="1" Margin="8,2,0,0">
                <TextBlock x:Name="StatsTitle" FontSize="15" FontWeight="SemiBold" TextTrimming="CharacterEllipsis"/>
                <TextBlock x:Name="StatsSub" FontSize="12" Foreground="#A2A19C" Margin="0,1,0,0" TextTrimming="CharacterEllipsis"/>
              </StackPanel>
              <Button x:Name="StatsRefresh" Grid.Column="2" Style="{StaticResource IconBtn}" ToolTip="Пересчитать" VerticalAlignment="Top" Margin="0,0,2,0">
                <Grid Width="32" Height="32">
                  <Border x:Name="StatsRefreshRing" CornerRadius="8" Background="{DynamicResource AccentTintBrush}" BorderBrush="{DynamicResource AccentBrush}" BorderThickness="1" Opacity="0"/>
                  <TextBlock x:Name="StatsRefreshIcon" Text="&#xE72C;" FontFamily="{StaticResource Icons}" FontSize="12"
                             HorizontalAlignment="Center" VerticalAlignment="Center" RenderTransformOrigin="0.5,0.5">
                    <TextBlock.RenderTransform>
                      <TransformGroup>
                        <ScaleTransform x:Name="StatsRefreshScale" ScaleX="1" ScaleY="1"/>
                        <RotateTransform x:Name="StatsRefreshRot" Angle="0"/>
                      </TransformGroup>
                    </TextBlock.RenderTransform>
                  </TextBlock>
                </Grid>
              </Button>
            </Grid>
            <StackPanel Grid.Row="1" Margin="2,12,0,2">
              <WrapPanel>
                <RadioButton x:Name="PeriodToday" GroupName="period" Style="{StaticResource Chip}" Content="Сегодня" Tag="today"/>
                <RadioButton x:Name="Period7" GroupName="period" Style="{StaticResource Chip}" Content="7 дней" Tag="7"/>
                <RadioButton x:Name="Period30" GroupName="period" Style="{StaticResource Chip}" Content="30 дней" Tag="30"/>
                <RadioButton x:Name="PeriodAll" GroupName="period" Style="{StaticResource Chip}" Content="Всё время" Tag="all" IsChecked="True"/>
              </WrapPanel>
              <WrapPanel x:Name="StatsServicesRow" Orientation="Horizontal" Margin="0,2,0,2" Visibility="Collapsed">
                <CheckBox x:Name="SvcGemini" Style="{StaticResource ServiceCheck}" Content="Gemini" IsChecked="True" ToolTip="Учитывать аккаунты Antigravity / Gemini">
                  <CheckBox.Tag><SolidColorBrush Color="#5AA9FA"/></CheckBox.Tag>
                </CheckBox>
                <CheckBox x:Name="SvcCodex" Style="{StaticResource ServiceCheck}" Content="Codex (GPT)" IsChecked="True" ToolTip="Учитывать окружения Codex / GPT">
                  <CheckBox.Tag><SolidColorBrush Color="#22BC88"/></CheckBox.Tag>
                </CheckBox>
              </WrapPanel>
            </StackPanel>
            <Border x:Name="StatsProgressWrap" Grid.Row="2" Height="2" Margin="2,0,10,0" VerticalAlignment="Top"
                    CornerRadius="1" Background="#181816" ClipToBounds="True" Visibility="Collapsed" Panel.ZIndex="10">
              <Border x:Name="StatsProgressPill" Width="150" Height="2" CornerRadius="1" HorizontalAlignment="Left">
                <Border.RenderTransform>
                  <TranslateTransform x:Name="StatsProgressTrans" X="-160"/>
                </Border.RenderTransform>
              </Border>
            </Border>
            <ScrollViewer Grid.Row="2" Margin="0,4,0,0" Padding="2,0,8,0" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
              <StackPanel x:Name="StatsBody"/>
            </ScrollViewer>
          </Grid>
        </Border>

        <!-- Новый аккаунт -->
        <Border x:Name="CreateOverlay" Grid.RowSpan="4" Background="#CC141414" CornerRadius="16" Visibility="Collapsed">
          <Border Background="#181816" BorderBrush="#292927" BorderThickness="1" CornerRadius="14" Padding="18" Margin="20" VerticalAlignment="Center">
            <StackPanel>
              <TextBlock Text="Новый аккаунт" FontSize="16" FontWeight="SemiBold"/>
              <TextBlock Text="Отдельный профиль Antigravity со своим входом в Google." Foreground="#A2A19C" TextWrapping="Wrap" Margin="0,4,0,14"/>

              <TextBlock Text="Имя профиля" Foreground="#A2A19C" FontSize="12" Margin="0,0,0,5"/>
              <TextBox x:Name="NewName" Style="{StaticResource Input}"/>
              <TextBlock Text="латиница, цифры, точка, _ и -" FontSize="11" Foreground="#5A5955" Margin="0,4,0,10"/>

              <TextBlock Text="Подпись, например почта аккаунта" Foreground="#A2A19C" FontSize="12" Margin="0,0,0,5"/>
              <TextBox x:Name="NewDesc" Style="{StaticResource Input}" Margin="0,0,0,12"/>

              <TextBlock Text="Настройки редактора" Foreground="#A2A19C" FontSize="12" Margin="0,0,0,6"/>
              <WrapPanel>
                <RadioButton x:Name="ModeClean" GroupName="mode" Style="{StaticResource Chip}" Content="Чистые" IsChecked="True"/>
                <RadioButton x:Name="ModeInherit" GroupName="mode" Style="{StaticResource Chip}" Content="Как в основном"/>
                <RadioButton x:Name="ModeClone" GroupName="mode" Style="{StaticResource Chip}" Content="Копия профиля"/>
              </WrapPanel>
              <WrapPanel x:Name="ClonePanel" Visibility="Collapsed" Margin="0,2,0,0"/>
              <TextBlock Text="Токены и вход никогда не копируются." FontSize="11" Foreground="#5A5955" Margin="0,2,0,0"/>

              <CheckBox x:Name="NewLaunch" Style="{StaticResource Switch}" Content="Запустить сразу" IsChecked="True" Margin="0,14,0,0"/>

              <TextBlock x:Name="NewError" Foreground="#E08161" TextWrapping="Wrap" Margin="0,12,0,0" Visibility="Collapsed"/>

              <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,16,0,0">
                <Button x:Name="NewCancel" Style="{StaticResource GhostBtn}" Content="Отмена" Margin="0,0,8,0"/>
                <Button x:Name="NewOk" Style="{StaticResource PrimaryBtn}" Content="Создать"/>
              </StackPanel>
            </StackPanel>
          </Border>
        </Border>

        <!-- Диалог: подтверждение / ввод -->
        <Border x:Name="DialogOverlay" Grid.RowSpan="4" Background="#CC141414" CornerRadius="16" Visibility="Collapsed">
          <Border Background="#181816" BorderBrush="#292927" BorderThickness="1" CornerRadius="14" Padding="18" Margin="20" VerticalAlignment="Center">
            <StackPanel>
              <TextBlock x:Name="DialogTitle" FontSize="16" FontWeight="SemiBold"/>
              <TextBlock x:Name="DialogText" Foreground="#A2A19C" TextWrapping="Wrap" Margin="0,6,0,0"/>
              <TextBox x:Name="DialogInput" Style="{StaticResource Input}" Margin="0,12,0,0" Visibility="Collapsed"/>
              <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,18,0,0">
                <Button x:Name="DialogCancel" Style="{StaticResource GhostBtn}" Content="Отмена" Margin="0,0,8,0"/>
                <Button x:Name="DialogOk" Style="{StaticResource PrimaryBtn}" Content="OK"/>
              </StackPanel>
            </StackPanel>
          </Border>
        </Border>

        <!-- Настройки аккаунта -->
        <Border x:Name="AccountOverlay" Grid.RowSpan="4" Background="#CC141414" CornerRadius="16" Visibility="Collapsed">
          <Border Background="#181816" BorderBrush="#292927" BorderThickness="1" CornerRadius="14" Padding="18" Margin="20" VerticalAlignment="Center">
            <Grid>
              <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
                <RowDefinition Height="Auto"/>
              </Grid.RowDefinitions>

              <Grid Margin="0,0,0,12">
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="Auto"/>
                  <ColumnDefinition Width="*"/>
                </Grid.ColumnDefinitions>
                <Border x:Name="AccAvatarPreview" Width="32" Height="32" CornerRadius="9" Margin="0,0,10,0" VerticalAlignment="Center">
                  <TextBlock x:Name="AccAvatarInitial" HorizontalAlignment="Center" VerticalAlignment="Center" FontSize="14" FontWeight="SemiBold"/>
                </Border>
                <TextBlock x:Name="AccTitle" Grid.Column="1" FontSize="16" FontWeight="SemiBold" TextTrimming="CharacterEllipsis" VerticalAlignment="Center"/>
              </Grid>

              <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                <StackPanel>
                  <TextBlock Text="Цвет иконки" Foreground="#A2A19C" FontSize="12" Margin="0,0,0,6"/>
                  <WrapPanel x:Name="AccColorsPanel" Margin="0,0,0,8"/>

                  <TextBlock Text="Ярлыки" Foreground="#A2A19C" FontSize="12" Margin="0,4,0,6"/>
                  <WrapPanel x:Name="AccTagsPanel" Background="Transparent" Margin="0,0,0,4"/>
                  <Border x:Name="AccTagEditor" Visibility="Collapsed" Background="#141414" BorderBrush="#292927" BorderThickness="1" CornerRadius="9" Padding="10,8,10,4" Margin="0,0,0,8">
                    <StackPanel>
                      <Grid Margin="0,0,0,7">
                        <Grid.ColumnDefinitions>
                          <ColumnDefinition Width="*"/>
                          <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>
                        <TextBlock x:Name="AccTagEditorTitle" FontSize="11.5" Foreground="#D7D4CD" VerticalAlignment="Center" TextTrimming="CharacterEllipsis"/>
                        <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
                          <Button x:Name="AccTagMoveLeft" Style="{StaticResource IconBtn}" Width="24" Height="22" FontSize="10" Content="&#xE76B;" ToolTip="Сдвинуть левее"/>
                          <Button x:Name="AccTagMoveRight" Style="{StaticResource IconBtn}" Width="24" Height="22" FontSize="10" Content="&#xE76C;" Margin="2,0,0,0" ToolTip="Сдвинуть правее"/>
                        </StackPanel>
                      </Grid>
                      <WrapPanel x:Name="AccTagColorsPanel"/>
                    </StackPanel>
                  </Border>
                  <WrapPanel x:Name="AccQuickTags" Visibility="Collapsed" Margin="0,0,0,4"/>
                  <Grid Margin="0,2,0,0">
                    <Grid.ColumnDefinitions>
                      <ColumnDefinition Width="*"/>
                      <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>
                    <TextBox x:Name="AccBadgeInput" Style="{StaticResource Input}"/>
                    <Button x:Name="AccBadgeAdd" Grid.Column="1" Style="{StaticResource SoftBtn}" Content="+" Width="36" Padding="0" Margin="6,0,0,0" FontSize="16" FontWeight="SemiBold" ToolTip="Добавить ярлык"/>
                  </Grid>
                  <TextBlock Text="Перетаскивайте ярлыки, чтобы менять порядок. Нажмите на ярлык для выбора цвета, × — удалить." FontSize="11" Foreground="#5A5955" TextWrapping="Wrap" Margin="0,4,0,14"/>

                  <StackPanel x:Name="AccQuotasSection">
                    <TextBlock Text="Панель лимитов" Foreground="#A2A19C" FontSize="12" Margin="0,0,0,8"/>
                    <StackPanel x:Name="AccQuotasGemini">
                      <CheckBox x:Name="QOptG5h" Style="{StaticResource Switch}" Content="5-часовой лимит · Google (Gemini)" Margin="0,0,0,8"/>
                      <CheckBox x:Name="QOptGWeek" Style="{StaticResource Switch}" Content="Недельный лимит · Google (Gemini)" Margin="0,0,0,8"/>
                      <CheckBox x:Name="QOptO5h" Style="{StaticResource Switch}" Content="5-часовой лимит · не-Google (Claude, GPT)" Margin="0,0,0,8"/>
                      <CheckBox x:Name="QOptOWeek" Style="{StaticResource Switch}" Content="Недельный лимит · не-Google (Claude, GPT)" Margin="0,0,0,4"/>
                    </StackPanel>
                    <StackPanel x:Name="AccQuotasCodex" Visibility="Collapsed">
                      <CheckBox x:Name="QOptC5h" Style="{StaticResource Switch}" Content="5-часовой лимит · Codex (GPT)" Margin="0,0,0,8"/>
                      <CheckBox x:Name="QOptCWeek" Style="{StaticResource Switch}" Content="Недельный лимит · Codex (GPT)" Margin="0,0,0,4"/>
                    </StackPanel>
                  </StackPanel>
                </StackPanel>
              </ScrollViewer>

              <StackPanel Grid.Row="2" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,16,0,0">
                <Button x:Name="AccCancel" Style="{StaticResource GhostBtn}" Content="Отмена" Margin="0,0,8,0"/>
                <Button x:Name="AccSave" Style="{StaticResource PrimaryBtn}" Content="Сохранить"/>
              </StackPanel>
            </Grid>
          </Border>
        </Border>

        <!-- Codex: подключить существующее или создать новое окружение -->
        <Border x:Name="CodexOverlay" Grid.RowSpan="4" Background="#CC141414" CornerRadius="16" Visibility="Collapsed">
          <Border Background="#181816" BorderBrush="#292927" BorderThickness="1" CornerRadius="14" Padding="18" Margin="20" VerticalAlignment="Center">
            <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled" MaxHeight="520">
              <StackPanel>
                <TextBlock Text="Окружение Codex" FontSize="16" FontWeight="SemiBold"/>
                <TextBlock Text="Подключите уже готовый профиль (CODEX_HOME с auth.json) без повторного входа или создайте новый." Foreground="#A2A19C" TextWrapping="Wrap" Margin="0,4,0,12"/>

                <WrapPanel Margin="0,0,0,6">
                  <RadioButton x:Name="CodexModeConnect" GroupName="codexmode" Style="{StaticResource Chip}" Content="Подключить готовое" IsChecked="True"/>
                  <RadioButton x:Name="CodexModeCreate" GroupName="codexmode" Style="{StaticResource Chip}" Content="Создать новое"/>
                </WrapPanel>

                <StackPanel x:Name="CodexConnectFields">
                  <TextBlock Text="Папка окружения (CODEX_HOME или папка профиля)" Foreground="#A2A19C" FontSize="12" Margin="0,4,0,5"/>
                  <Grid>
                    <Grid.ColumnDefinitions>
                      <ColumnDefinition Width="*"/>
                      <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>
                    <TextBox x:Name="CodexPathInput" Style="{StaticResource Input}"/>
                    <Button x:Name="CodexBrowseBtn" Grid.Column="1" Style="{StaticResource SoftBtn}" Content="Обзор…" Margin="6,0,0,0" Padding="12,7"/>
                  </Grid>
                  <Border x:Name="CodexDetectBox" CornerRadius="8" Background="#11372A" BorderBrush="#0CA370" BorderThickness="1" Padding="10,7" Margin="0,8,0,0" Visibility="Collapsed">
                    <TextBlock x:Name="CodexDetectText" FontSize="11.5" Foreground="#19C58D" TextWrapping="Wrap"/>
                  </Border>

                  <TextBlock Text="Папка данных окна (--user-data-dir, необязательно)" Foreground="#A2A19C" FontSize="12" Margin="0,10,0,5"/>
                  <Grid>
                    <Grid.ColumnDefinitions>
                      <ColumnDefinition Width="*"/>
                      <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>
                    <TextBox x:Name="CodexUserDataInput" Style="{StaticResource Input}"/>
                    <Button x:Name="CodexUserDataBrowseBtn" Grid.Column="1" Style="{StaticResource SoftBtn}" Content="Обзор…" Margin="6,0,0,0" Padding="12,7"/>
                  </Grid>
                  <TextBlock Text="Если оставить пустым, создастся отдельная папка окна — auth.json останется нетронутым." FontSize="11" Foreground="#5A5955" TextWrapping="Wrap" Margin="0,4,0,8"/>
                </StackPanel>

                <TextBlock Text="Имя окружения" Foreground="#A2A19C" FontSize="12" Margin="0,4,0,5"/>
                <TextBox x:Name="CodexNameInput" Style="{StaticResource Input}"/>
                <TextBlock Text="латиница, цифры, точка, _ и -" FontSize="11" Foreground="#5A5955" Margin="0,4,0,10"/>

                <TextBlock Text="Подпись (необязательно)" Foreground="#A2A19C" FontSize="12" Margin="0,0,0,5"/>
                <TextBox x:Name="CodexDescInput" Style="{StaticResource Input}" Margin="0,0,0,12"/>

                <CheckBox x:Name="CodexLaunchCheck" Style="{StaticResource Switch}" Content="Запустить сразу" IsChecked="False"/>

                <TextBlock x:Name="CodexError" Foreground="#E08161" TextWrapping="Wrap" Margin="0,10,0,0" Visibility="Collapsed"/>

                <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,16,0,0">
                  <Button x:Name="CodexCancel" Style="{StaticResource GhostBtn}" Content="Отмена" Margin="0,0,8,0"/>
                  <Button x:Name="CodexOk" Style="{StaticResource PrimaryBtn}" Content="Подключить"/>
                </StackPanel>
              </StackPanel>
            </ScrollViewer>
          </Border>
        </Border>

        <!-- Настройки хаба -->
        <Border x:Name="AppSettingsOverlay" Grid.RowSpan="4" Background="#CC141414" CornerRadius="16" Visibility="Collapsed">
          <Border Background="#181816" BorderBrush="#292927" BorderThickness="1" CornerRadius="14" Padding="18" Margin="20" VerticalAlignment="Center">
            <Grid>
              <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
                <RowDefinition Height="Auto"/>
              </Grid.RowDefinitions>

              <Grid Margin="0,0,0,14">
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="Auto"/>
                  <ColumnDefinition Width="*"/>
                </Grid.ColumnDefinitions>
                <Border Width="32" Height="32" CornerRadius="9" Background="#2A2925" BorderBrush="#292927" BorderThickness="1" Margin="0,0,10,0" VerticalAlignment="Center">
                  <TextBlock Text="&#xE713;" FontFamily="{StaticResource Icons}" FontSize="13.5" Foreground="#D7D4CD" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                </Border>
                <StackPanel Grid.Column="1" VerticalAlignment="Center">
                  <TextBlock Text="Настройки" FontSize="16" FontWeight="SemiBold"/>
                  <TextBlock x:Name="AppSettingsVerText" Text="Параметры хаба" FontSize="11.5" Foreground="#A2A19C" Margin="0,1,0,0"/>
                </StackPanel>
              </Grid>

              <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                <StackPanel>
                  <TextBlock Text="Отслеживаемые сервисы" Foreground="#A2A19C" FontSize="12" Margin="0,0,0,8"/>

                  <Border Background="#141414" BorderBrush="#292927" BorderThickness="1" CornerRadius="10" Padding="12,10" Margin="0,0,0,8">
                    <Grid>
                      <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="Auto"/>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="Auto"/>
                      </Grid.ColumnDefinitions>
                      <Ellipse Width="8" Height="8" Fill="{DynamicResource AccentBrush}" VerticalAlignment="Center" Margin="0,0,10,0"/>
                      <StackPanel Grid.Column="1" VerticalAlignment="Center" Margin="0,0,10,0">
                        <TextBlock Text="Gemini" FontSize="13.5" FontWeight="SemiBold"/>
                        <TextBlock Text="Аккаунты и профили Antigravity" FontSize="11.5" Foreground="#7C7C74" Margin="0,1,0,0"/>
                      </StackPanel>
                      <CheckBox x:Name="AppSvcGemini" Grid.Column="2" Style="{StaticResource Switch}" VerticalAlignment="Center"/>
                    </Grid>
                  </Border>

                  <Border Background="#141414" BorderBrush="#292927" BorderThickness="1" CornerRadius="10" Padding="12,10" Margin="0,0,0,6">
                    <StackPanel>
                      <Grid>
                        <Grid.ColumnDefinitions>
                          <ColumnDefinition Width="Auto"/>
                          <ColumnDefinition Width="*"/>
                          <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>
                        <Ellipse Width="8" Height="8" Fill="#22BC88" VerticalAlignment="Center" Margin="0,0,10,0"/>
                        <StackPanel Grid.Column="1" VerticalAlignment="Center" Margin="0,0,10,0">
                          <TextBlock Text="Codex" FontSize="13.5" FontWeight="SemiBold"/>
                          <TextBlock Text="Окружения Codex Desktop (GPT)" FontSize="11.5" Foreground="#7C7C74" Margin="0,1,0,0"/>
                        </StackPanel>
                        <CheckBox x:Name="AppSvcCodex" Grid.Column="2" Style="{StaticResource Switch}" VerticalAlignment="Center"/>
                      </Grid>
                      <Button x:Name="AppCodexPathBtn" Style="{StaticResource GhostBtn}" HorizontalAlignment="Left" Padding="4,4,8,2" Margin="14,6,0,0" ToolTip="Указать путь к Codex.exe вручную">
                        <StackPanel Orientation="Horizontal">
                          <TextBlock Text="&#xE8B7;" FontFamily="{StaticResource Icons}" FontSize="11" Foreground="#A2A19C" VerticalAlignment="Center" Margin="0,1,6,0"/>
                          <TextBlock Text="Путь к приложению Codex…" FontSize="11.5" Foreground="#A2A19C" VerticalAlignment="Center"/>
                        </StackPanel>
                      </Button>
                    </StackPanel>
                  </Border>

                  <TextBlock x:Name="AppSettingsHint" Text="Должен быть включён хотя бы один сервис." FontSize="11.5" Foreground="#EABA34" Margin="2,4,0,0" Visibility="Collapsed"/>
                  <TextBlock Text="Отключённые сервисы скрываются из хаба, не опрашивают лимиты и не учитываются в общей статистике." FontSize="11" Foreground="#5A5955" TextWrapping="Wrap" Margin="2,4,0,14"/>

                  <TextBlock Text="Оформление" Foreground="#A2A19C" FontSize="12" Margin="0,0,0,8"/>

                  <Border Background="#141414" BorderBrush="#292927" BorderThickness="1" CornerRadius="10" Padding="10,10,10,4" Margin="0,0,0,14">
                    <StackPanel>
                      <TextBlock Text="Акцентная тема хаба" FontSize="12.5" FontWeight="SemiBold" Foreground="#D7D4CD" Margin="2,0,0,8"/>
                      <WrapPanel x:Name="AppThemesPanel"/>
                    </StackPanel>
                  </Border>

                  <TextBlock Text="Обновления" Foreground="#A2A19C" FontSize="12" Margin="0,0,0,8"/>

                  <Border Background="#141414" BorderBrush="#292927" BorderThickness="1" CornerRadius="10" Padding="12,10">
                    <StackPanel>
                      <Grid>
                        <Grid.ColumnDefinitions>
                          <ColumnDefinition Width="*"/>
                          <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>
                        <StackPanel VerticalAlignment="Center" Margin="0,0,10,0">
                          <TextBlock Text="Проверять релизы на GitHub" FontSize="13" FontWeight="SemiBold"/>
                          <TextBlock x:Name="AppUpdateVerSub" Text="Текущая версия" FontSize="11.5" Foreground="#7C7C74" Margin="0,1,0,0"/>
                        </StackPanel>
                        <CheckBox x:Name="AppAutoUpdate" Grid.Column="1" Style="{StaticResource Switch}" VerticalAlignment="Center"/>
                      </Grid>
                      <Grid Margin="0,10,0,0">
                        <Grid.ColumnDefinitions>
                          <ColumnDefinition Width="*"/>
                          <ColumnDefinition Width="Auto"/>
                          <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>
                        <TextBlock x:Name="AppUpdateStatus" Text="" FontSize="11.5" Foreground="#A2A19C" VerticalAlignment="Center" TextWrapping="Wrap" Margin="0,0,8,0"/>
                        <Button x:Name="AppOpenUpdateBtn" Grid.Column="1" Style="{StaticResource PrimaryBtn}" Content="Обновить…" Padding="10,5" FontSize="12" Margin="0,0,6,0" Visibility="Collapsed"/>
                        <Button x:Name="AppCheckUpdateBtn" Grid.Column="2" Style="{StaticResource SoftBtn}" Content="Проверить" Padding="10,5" FontSize="12"/>
                      </Grid>
                    </StackPanel>
                  </Border>
                </StackPanel>
              </ScrollViewer>

              <StackPanel Grid.Row="2" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,16,0,0">
                <Button x:Name="AppSettingsCancel" Style="{StaticResource GhostBtn}" Content="Отмена" Margin="0,0,8,0"/>
                <Button x:Name="AppSettingsSave" Style="{StaticResource PrimaryBtn}" Content="Сохранить"/>
              </StackPanel>
            </Grid>
          </Border>
        </Border>

        <!-- Модальное окно обновления -->
        <Border x:Name="UpdateOverlay" Grid.RowSpan="4" Background="#CC141414" CornerRadius="16" Visibility="Collapsed">
          <Border Background="#181816" BorderBrush="#292927" BorderThickness="1" CornerRadius="14" Padding="18" Margin="20" VerticalAlignment="Center">
            <StackPanel>
              <Grid Margin="0,0,0,12">
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="Auto"/>
                  <ColumnDefinition Width="*"/>
                </Grid.ColumnDefinitions>
                <Border Width="34" Height="34" CornerRadius="9" Background="{DynamicResource AccentTintBrush}" BorderBrush="{DynamicResource AccentBorderBrush}" BorderThickness="1" Margin="0,0,10,0" VerticalAlignment="Center">
                  <TextBlock Text="&#xE896;" FontFamily="{StaticResource Icons}" FontSize="14" Foreground="{DynamicResource AccentBrush}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                </Border>
                <StackPanel Grid.Column="1" VerticalAlignment="Center">
                  <TextBlock x:Name="UpdateModalTitle" Text="Доступно обновление" FontSize="16" FontWeight="SemiBold" TextTrimming="CharacterEllipsis"/>
                  <TextBlock x:Name="UpdateModalVer" Text="" FontSize="12" Foreground="{DynamicResource AccentBrush}" Margin="0,1,0,0"/>
                </StackPanel>
              </Grid>

              <Border Background="#141414" BorderBrush="#292927" BorderThickness="1" CornerRadius="10" Padding="12,10" MaxHeight="220">
                <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                  <TextBlock x:Name="UpdateModalNotes" Text="" FontSize="12" Foreground="#D7D4CD" TextWrapping="Wrap" LineHeight="18"/>
                </ScrollViewer>
              </Border>

              <TextBlock x:Name="UpdateModalStatus" Text="" FontSize="12" Foreground="{DynamicResource AccentBrush}" TextWrapping="Wrap" Margin="2,10,0,0" Visibility="Collapsed"/>

              <Grid Margin="0,16,0,0">
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="Auto"/>
                  <ColumnDefinition Width="*"/>
                  <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <Button x:Name="UpdateOpenGithub" Style="{StaticResource GhostBtn}" Padding="8,7" ToolTip="Открыть релиз на GitHub">
                  <StackPanel Orientation="Horizontal">
                    <TextBlock Text="&#xE8A7;" FontFamily="{StaticResource Icons}" FontSize="11" Foreground="#A2A19C" VerticalAlignment="Center" Margin="0,1,6,0"/>
                    <TextBlock Text="GitHub" FontSize="12" Foreground="#A2A19C" VerticalAlignment="Center"/>
                  </StackPanel>
                </Button>
                <StackPanel Grid.Column="2" Orientation="Horizontal">
                  <Button x:Name="UpdateCancel" Style="{StaticResource GhostBtn}" Content="Позже" Margin="0,0,8,0"/>
                  <Button x:Name="UpdateInstall" Style="{StaticResource PrimaryBtn}" Content="Установить"/>
                </StackPanel>
              </Grid>
            </StackPanel>
          </Border>
        </Border>

        <!-- Настройка пути к Codex Desktop -->
        <Border x:Name="CodexAppOverlay" Grid.RowSpan="4" Background="#CC141414" CornerRadius="16" Visibility="Collapsed">
          <Border Background="#181816" BorderBrush="#292927" BorderThickness="1" CornerRadius="14" Padding="18" Margin="20" VerticalAlignment="Center">
            <StackPanel>
              <TextBlock Text="Приложение Codex Desktop" FontSize="16" FontWeight="SemiBold"/>
              <TextBlock x:Name="CodexAppDetectedText" Foreground="#A2A19C" TextWrapping="Wrap" FontSize="12" Margin="0,6,0,12"/>

              <TextBlock Text="Путь к Codex.exe (оставьте пустым для автопоиска MSIX / .exe)" Foreground="#A2A19C" FontSize="12" Margin="0,0,0,5"/>
              <Grid>
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="*"/>
                  <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <TextBox x:Name="CodexBinInput" Style="{StaticResource Input}"/>
                <Button x:Name="CodexBinBrowse" Grid.Column="1" Style="{StaticResource SoftBtn}" Content="Обзор…" Margin="6,0,0,0" Padding="12,7"/>
              </Grid>

              <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,16,0,0">
                <Button x:Name="CodexBinAuto" Style="{StaticResource GhostBtn}" Content="Сбросить (авто)" Margin="0,0,8,0"/>
                <Button x:Name="CodexAppCancel" Style="{StaticResource GhostBtn}" Content="Отмена" Margin="0,0,8,0"/>
                <Button x:Name="CodexAppSave" Style="{StaticResource PrimaryBtn}" Content="Сохранить"/>
              </StackPanel>
            </StackPanel>
          </Border>
        </Border>

        <!-- Вертикальное изменение высоты окна -->
        <Thumb x:Name="ResizeTop" Grid.RowSpan="4" VerticalAlignment="Top" Height="6" Margin="18,0,18,0" Cursor="SizeNS" Panel.ZIndex="200">
          <Thumb.Template>
            <ControlTemplate TargetType="Thumb"><Border Background="Transparent"/></ControlTemplate>
          </Thumb.Template>
        </Thumb>
        <Thumb x:Name="ResizeBottom" Grid.RowSpan="4" VerticalAlignment="Bottom" Height="10" Margin="18,0,18,0" Cursor="SizeNS" Panel.ZIndex="200" ToolTip="Потяните, чтобы изменить высоту окна">
          <Thumb.Template>
            <ControlTemplate TargetType="Thumb">
              <Grid Background="Transparent">
                <Border x:Name="Grip" Width="38" Height="3" CornerRadius="1.5" Background="#292927" VerticalAlignment="Bottom" Margin="0,0,0,3"/>
              </Grid>
              <ControlTemplate.Triggers>
                <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Grip" Property="Background" Value="{DynamicResource AccentBrush}"/></Trigger>
                <Trigger Property="IsDragging" Value="True"><Setter TargetName="Grip" Property="Background" Value="{DynamicResource AccentBrush}"/></Trigger>
              </ControlTemplate.Triggers>
            </ControlTemplate>
          </Thumb.Template>
        </Thumb>
      </Grid>
    </Border>
  </Grid>
</Window>
'@

$CardXaml = @'
<Border xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Style="{DynamicResource Card}" Cursor="Hand">
  <Grid>
    <Grid.ColumnDefinitions>
      <ColumnDefinition Width="Auto"/>
      <ColumnDefinition Width="*"/>
      <ColumnDefinition Width="Auto"/>
      <ColumnDefinition Width="Auto"/>
      <ColumnDefinition Width="Auto"/>
    </Grid.ColumnDefinitions>
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>
    <Grid Width="40" Height="40" VerticalAlignment="Center">
      <Border x:Name="Avatar" CornerRadius="11" Background="__COLOR__">
        <TextBlock Text="__INITIAL__" HorizontalAlignment="Center" VerticalAlignment="Center" FontSize="16" FontWeight="SemiBold" Foreground="__FG__"/>
      </Border>
      <Ellipse x:Name="Dot" Width="13" Height="13" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,-3,-3"
               Stroke="#181816" StrokeThickness="2.5" Fill="#5A5955"/>
    </Grid>
    <StackPanel Grid.Column="1" Margin="12,0,6,0" VerticalAlignment="Center">
      <WrapPanel x:Name="TitleRow" Orientation="Horizontal">
        <TextBlock Text="__TITLE__" FontSize="14" FontWeight="SemiBold" MaxWidth="200" TextTrimming="CharacterEllipsis" VerticalAlignment="Center" Margin="0,0,6,2"/>
        <Border x:Name="MainBadge" CornerRadius="5" Background="#2A2925" BorderBrush="#292927" BorderThickness="1" Padding="5,1,5,1.5" Margin="0,1,4,2" VerticalAlignment="Center" Visibility="Collapsed">
          <TextBlock Text="Основной" FontSize="10" FontWeight="SemiBold" Foreground="#D7D4CD"/>
        </Border>
        <Border x:Name="Plan" CornerRadius="5" Background="#252645" Padding="5,1,5,1.5" Margin="0,1,4,2" VerticalAlignment="Center" Visibility="Collapsed" Cursor="Hand" ToolTip="Нажмите, чтобы настроить ярлыки">
          <TextBlock x:Name="PlanText" FontSize="10" FontWeight="SemiBold" Foreground="#ACB1F3"/>
        </Border>
      </WrapPanel>
      <TextBlock x:Name="Sub" Text="__SUB__" FontSize="12" Foreground="#A2A19C" Margin="0,1,0,0" TextTrimming="CharacterEllipsis"/>
    </StackPanel>
    <Button x:Name="Primary" Grid.Column="2" MinWidth="96" VerticalAlignment="Center"/>
    <Button x:Name="Browser" Grid.Column="3" Margin="2,0,0,0" Content="&#xE774;" ToolTip="Открыть только браузер этого аккаунта" VerticalAlignment="Center"/>
    <Button x:Name="More" Grid.Column="4" Margin="4,0,-4,0" Content="&#xE712;" ToolTip="Ещё" VerticalAlignment="Center"/>
    <StackPanel x:Name="Quotas" Grid.Row="1" Grid.Column="0" Grid.ColumnSpan="5" Margin="0,6,0,0">__QUOTAS__</StackPanel>
  </Grid>
</Border>
'@

# Строка лимита внутри карточки: компактная строка с кольцом прогресса
$QuotaRowXaml = @'
<Grid Margin="0,2,0,2" Opacity="__OP__" ToolTip="__TIP__" Background="Transparent">
  <Grid.ColumnDefinitions>
    <ColumnDefinition Width="*"/>
    <ColumnDefinition Width="Auto"/>
  </Grid.ColumnDefinitions>
  <TextBlock FontSize="11.5" TextTrimming="CharacterEllipsis" VerticalAlignment="Center"><Run Text="__LABEL__" Foreground="#D7D4CD"/><Run Text="__RESET__" Foreground="#7C7C74"/></TextBlock>
  <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center" Margin="8,0,0,0">
    <TextBlock Text="__PCT__" FontSize="11.5" FontWeight="__FW__" Foreground="__PCTFG__" VerticalAlignment="Center"/>
    <Grid Width="16" Height="16" Margin="6,0,0,0" VerticalAlignment="Center">
      <Ellipse Width="16" Height="16" Stroke="#2A2927" StrokeThickness="2.2"/>
      <Path Stroke="__COLOR__" StrokeThickness="2.2" StrokeStartLineCap="Round" StrokeEndLineCap="Round" Data="__ARC__"/>
    </Grid>
  </StackPanel>
</Grid>
'@

# иконки семейств моделей для строк лимитов (векторные, без внешних файлов)
$IconGeminiXaml = '<Viewbox Width="16" Height="16" HorizontalAlignment="Center" VerticalAlignment="Center" ToolTip="Gemini"><Canvas Width="24" Height="24"><Path Data="M12,24 C12,17.4 17.4,12 24,12 C17.4,12 12,6.6 12,0 C12,6.6 6.6,12 0,12 C6.6,12 12,17.4 12,24 Z"><Path.Fill><LinearGradientBrush StartPoint="0,0" EndPoint="1,1"><GradientStop Color="#4C8DF6" Offset="0"/><GradientStop Color="#A06CD5" Offset="0.55"/><GradientStop Color="#F0647A" Offset="1"/></LinearGradientBrush></Path.Fill></Path></Canvas></Viewbox>'
$claudeRays = for ($k = 0; $k -lt 12; $k++) {
    $ang = $k * [math]::PI / 6
    $rad = if ($k % 2) { 8.4 } else { 10.6 }
    'M12,12 L{0},{1}' -f ((12 + $rad * [math]::Sin($ang)).ToString('0.##', [Globalization.CultureInfo]::InvariantCulture)), ((12 - $rad * [math]::Cos($ang)).ToString('0.##', [Globalization.CultureInfo]::InvariantCulture))
}
$IconClaudeXaml = '<Viewbox Width="16" Height="16" HorizontalAlignment="Center" VerticalAlignment="Center" ToolTip="Claude и GPT"><Canvas Width="24" Height="24"><Path Data="' + ($claudeRays -join ' ') + '" Stroke="#E08161" StrokeThickness="2.2" StrokeStartLineCap="Round" StrokeEndLineCap="Round"/></Canvas></Viewbox>'

# --- вспомогательное ----------------------------------------------------------
function Esc([string]$s) { [Security.SecurityElement]::Escape([string]$s) }

function Get-Plural([int64]$n, [string]$one, [string]$few, [string]$many) {
    $a = [math]::Abs($n)
    $m10 = $a % 10; $m100 = $a % 100
    if ($m10 -eq 1 -and $m100 -ne 11) { return $one }
    if ($m10 -ge 2 -and $m10 -le 4 -and ($m100 -lt 12 -or $m100 -gt 14)) { return $few }
    return $many
}

function Get-ExeIcon([string]$path) {
    try {
        $ico = [System.Drawing.Icon]::ExtractAssociatedIcon($path)
        return [System.Windows.Interop.Imaging]::CreateBitmapSourceFromHIcon(
            $ico.Handle, [System.Windows.Int32Rect]::Empty,
            [System.Windows.Media.Imaging.BitmapSizeOptions]::FromEmptyOptions())
    } catch { return $null }
}

function Get-ColorFor([string]$name) {
    $sum = 0
    foreach ($ch in $name.ToCharArray()) { $sum += [int]$ch }
    return $Palette[$sum % $Palette.Count]
}

function Get-AccountColor([string]$id, [string]$fallbackName) {
    if ($id -and $script:Colors.ContainsKey($id)) {
        $hex = [string]$script:Colors[$id]
        if ($hex -match '^#[0-9A-Fa-f]{6}$') { return $hex }
    }
    return (Get-ColorFor $fallbackName)
}

function Get-ContrastFg([string]$hex) {
    try {
        $c = [Windows.Media.ColorConverter]::ConvertFromString($hex)
        $luma = 0.299 * $c.R + 0.587 * $c.G + 0.114 * $c.B
        if ($luma -lt 140) { return '#FFFFFF' }
    } catch {}
    return '#141414'
}

function Blend-Hex([int]$r1, [int]$g1, [int]$b1, [int]$r2, [int]$g2, [int]$b2, [double]$t) {
    $r = [int][math]::Max(0, [math]::Min(255, [math]::Round($r1 + ($r2 - $r1) * $t)))
    $g = [int][math]::Max(0, [math]::Min(255, [math]::Round($g1 + ($g2 - $g1) * $t)))
    $b = [int][math]::Max(0, [math]::Min(255, [math]::Round($b1 + ($b2 - $b1) * $t)))
    return ('#{0:X2}{1:X2}{2:X2}' -f $r, $g, $b)
}

function Resolve-HubTheme([string]$hex) {
    $h = if ($hex -and $hex.Trim() -match '^#[0-9A-Fa-f]{6}$') { $hex.Trim().ToUpperInvariant() } else { '#5AA9FA' }
    $c = [Windows.Media.ColorConverter]::ConvertFromString($h)
    return [pscustomobject]@{
        Accent = $h
        Light  = (Blend-Hex $c.R $c.G $c.B 255 255 255 0.30)
        Sub    = (Blend-Hex 24 24 22 $c.R $c.G $c.B 0.72)
        Dim    = (Blend-Hex 24 24 22 $c.R $c.G $c.B 0.44)
        Border = (Blend-Hex 24 24 22 $c.R $c.G $c.B 0.36)
        Tint   = (Blend-Hex 24 24 22 $c.R $c.G $c.B 0.16)
        Fg     = (Get-ContrastFg $h)
    }
}

function Set-ThemeBrush([string]$key, [string]$hex) {
    $col = [Windows.Media.ColorConverter]::ConvertFromString($hex)
    $existing = $Window.Resources[$key]
    if ($existing -is [Windows.Media.SolidColorBrush] -and -not $existing.IsFrozen) {
        $existing.Color = $col
    } else {
        $Window.Resources[$key] = [Windows.Media.SolidColorBrush]::new($col)
    }
}

function Apply-HubTheme([string]$hex, [switch]$Rerender) {
    $th = Resolve-HubTheme $hex
    $script:Theme = $th
    if ($Window) {
        Set-ThemeBrush 'AccentBrush'       $th.Accent
        Set-ThemeBrush 'AccentFgBrush'     $th.Fg
        Set-ThemeBrush 'AccentTintBrush'   $th.Tint
        Set-ThemeBrush 'AccentBorderBrush' $th.Border
        Set-ThemeBrush 'AccentSubBrush'    $th.Sub
        $accBr = [Windows.Media.SolidColorBrush]::new([Windows.Media.ColorConverter]::ConvertFromString($th.Accent))
        if ($TabGemini) { $TabGemini.Tag = $accBr }
        if ($SvcGemini) { $SvcGemini.Tag = $accBr }
    }
    if ($Rerender) {
        $script:LastSig = ''
        Render
        Update-UpdateUi
        if ($StatsOverlay -and $StatsOverlay.Visibility -eq 'Visible') { Render-Stats }
    }
}

function Get-BadgeStyle([string]$tag, $colorMap = $null) {
    $map = if ($null -ne $colorMap) { $colorMap } else { $script:BadgeColors }
    $hex = ''
    if ($tag -and $map -and $map.ContainsKey($tag)) {
        $cand = ([string]$map[$tag]).Trim()
        if ($cand -match '^#[0-9A-Fa-f]{6}$') { $hex = $cand.ToUpperInvariant() }
    }
    if (-not $hex) {
        return [pscustomobject]@{
            Hex     = ''
            Bg      = '#252645'
            Border  = '#252645'
            Fg      = '#ACB1F3'
            CloseFg = '#A2A19C'
            Dot     = '#ACB1F3'
        }
    }
    try {
        $c = [Windows.Media.ColorConverter]::ConvertFromString($hex)
        $bg = Blend-Hex 24 24 22 $c.R $c.G $c.B 0.22
        $br = Blend-Hex 24 24 22 $c.R $c.G $c.B 0.44
        $luma = 0.299 * $c.R + 0.587 * $c.G + 0.114 * $c.B
        $wt = if ($luma -lt 185) { [math]::Max(0.18, [math]::Min(0.68, (205.0 - $luma) / 225.0)) } else { 0.12 }
        $fg = Blend-Hex $c.R $c.G $c.B 255 255 255 $wt
        $cf = [Windows.Media.ColorConverter]::ConvertFromString($fg)
        $cb = [Windows.Media.ColorConverter]::ConvertFromString($bg)
        $closeFg = Blend-Hex $cf.R $cf.G $cf.B $cb.R $cb.G $cb.B 0.26
        return [pscustomobject]@{
            Hex     = $hex
            Bg      = $bg
            Border  = $br
            Fg      = $fg
            CloseFg = $closeFg
            Dot     = $hex
        }
    } catch {
        return [pscustomobject]@{
            Hex     = ''
            Bg      = '#252645'
            Border  = '#252645'
            Fg      = '#ACB1F3'
            CloseFg = '#A2A19C'
            Dot     = '#ACB1F3'
        }
    }
}

function Read-TextUtf8([string]$path) { [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8) }

# Почта из токена профиля (id_token_email или полезная нагрузка JWT, токены никуда не уходят)
function Get-TokenEmail([string]$tokenFile) {
    try {
        $tok = Read-TextUtf8 $tokenFile | ConvertFrom-Json
        if ($tok.PSObject.Properties['id_token_email'] -and $tok.id_token_email) {
            return [string]$tok.id_token_email
        }
        if ($tok.PSObject.Properties['id_token'] -and $tok.id_token) {
            $payload = ([string]$tok.id_token).Split('.')[1].Replace('-', '+').Replace('_', '/')
            while ($payload.Length % 4) { $payload += '=' }
            $claims = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payload)) | ConvertFrom-Json
            return [string]$claims.email
        }
        return ''
    } catch { return '' }
}

function Test-ServiceEnabled([string]$svc) {
    return ($script:EnabledServices -contains $svc)
}

function Load-Cache {
    if (-not (Test-Path $script:CacheFile)) { return }
    try {
        $data = Read-TextUtf8 $script:CacheFile | ConvertFrom-Json
        foreach ($prop in $data.PSObject.Properties) {
            if ($prop.Name -eq '__models__') {
                foreach ($m in $prop.Value.PSObject.Properties) { $script:ModelLabels[$m.Name] = [string]$m.Value }
            } elseif ($prop.Name -eq '__order__') {
                $script:Order = @($prop.Value | ForEach-Object { [string]$_ } | Where-Object { $_ })
            } elseif ($prop.Name -eq '__badges__') {
                $script:Badges = @{}
                foreach ($b in $prop.Value.PSObject.Properties) {
                    $vals = @()
                    foreach ($item in @($b.Value)) {
                        $t = ([string]$item).Trim()
                        if ($t -and ($vals -notcontains $t)) { $vals += $t }
                    }
                    if ($vals.Count) { $script:Badges[$b.Name] = [object[]]$vals }
                }
            } elseif ($prop.Name -eq '__badge_colors__') {
                $script:BadgeColors = @{}
                foreach ($bc in $prop.Value.PSObject.Properties) {
                    $hex = ([string]$bc.Value).Trim()
                    if ($hex -match '^#[0-9A-Fa-f]{6}$') { $script:BadgeColors[$bc.Name] = $hex.ToUpperInvariant() }
                }
            } elseif ($prop.Name -eq '__colors__') {
                $script:Colors = @{}
                foreach ($c in $prop.Value.PSObject.Properties) {
                    $hex = ([string]$c.Value).Trim()
                    if ($hex -match '^#[0-9A-Fa-f]{6}$') { $script:Colors[$c.Name] = $hex.ToUpperInvariant() }
                }
            } elseif ($prop.Name -eq '__jio__') {
                # миграция старой метки __jio__ в __badges__
                foreach ($j in @($prop.Value)) {
                    $k = [string]$j
                    if ($k -and -not $script:Badges.ContainsKey($k)) { $script:Badges[$k] = [object[]]@('Jio') }
                }
            } elseif ($prop.Name -eq '__quota_prefs__') {
                $script:QuotaPrefs = @{}
                foreach ($q in $prop.Value.PSObject.Properties) {
                    $script:QuotaPrefs[$q.Name] = [object[]]@($q.Value | ForEach-Object { [string]$_ } | Where-Object { $_ })
                }
            } elseif ($prop.Name -eq '__window_height__') {
                try { $script:SavedHeight = [double]$prop.Value } catch {}
            } elseif ($prop.Name -eq '__provider__') {
                $pv = [string]$prop.Value
                if ($pv -eq 'gemini' -or $pv -eq 'codex') { $script:Provider = $pv }
            } elseif ($prop.Name -eq '__enabled_services__') {
                $svcs = @($prop.Value | ForEach-Object { ([string]$_).ToLowerInvariant().Trim() } | Where-Object { $_ -in 'gemini', 'codex' } | Select-Object -Unique)
                if ($svcs.Count -gt 0) { $script:EnabledServices = $svcs }
            } elseif ($prop.Name -eq '__auto_check_updates__') {
                $script:AutoCheckUpdates = [bool]$prop.Value
            } elseif ($prop.Name -eq '__hub_accent__') {
                $ha = ([string]$prop.Value).Trim()
                if ($ha -match '^#[0-9A-Fa-f]{6}$') { $script:HubAccent = $ha.ToUpperInvariant() }
            } elseif ($prop.Name -eq '__update_check_at__') {
                try {
                    if ($prop.Value) {
                        $script:UpdateCheckAt = [datetime]::Parse([string]$prop.Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
                    }
                } catch {}
            } elseif ($prop.Name -eq '__codex_bin__') {
                $script:CodexBin = [string]$prop.Value
            } elseif ($prop.Name -eq '__codex_order__') {
                $script:CodexOrder = @($prop.Value | ForEach-Object { [string]$_ } | Where-Object { $_ })
            } elseif ($prop.Name -eq '__codex_envs__') {
                $envs = @()
                foreach ($item in @($prop.Value)) {
                    if (-not $item) { continue }
                    $nm = ([string]$item.Name).Trim()
                    $ch = ([string]$item.CodexHome).Trim()
                    if (-not $nm -or -not $ch) { continue }
                    $envs += [pscustomobject]@{
                        Name        = $nm
                        Desc        = [string]$item.Desc
                        CodexHome   = $ch
                        UserDataDir = [string]$item.UserDataDir
                        Linked      = [bool]$item.Linked
                    }
                }
                $script:CodexEnvs = $envs
            } else {
                $script:Info[$prop.Name] = $prop.Value
            }
        }
    } catch {}
}

function Save-Cache {
    try {
        $keep = @('__main__') + @($script:Profiles | ForEach-Object { $_.Name })
        $keepCodex = @('codex:__main__') + @($script:CodexEnvs | ForEach-Object { "codex:$($_.Name)" }) + @($script:CodexRuntime | ForEach-Object { $_.Id })
        $badgesOut = [ordered]@{}
        foreach ($k in ($script:Badges.Keys | Sort-Object)) {
            $arr = @($script:Badges[$k] | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
            $okKey = if ($k -like 'codex:*') { (-not $script:CodexLoaded) -or ($keepCodex -contains $k) } else { (-not $script:ProfilesLoaded) -or ($keep -contains $k) }
            if ($okKey -and $arr.Count) { $badgesOut[$k] = [object[]]$arr }
        }
        $badgeColorsOut = [ordered]@{}
        foreach ($k in ($script:BadgeColors.Keys | Sort-Object)) {
            $hex = ([string]$script:BadgeColors[$k]).Trim()
            if ($k -and $hex -match '^#[0-9A-Fa-f]{6}$') { $badgeColorsOut[$k] = $hex.ToUpperInvariant() }
        }
        $colorsOut = [ordered]@{}
        foreach ($k in ($script:Colors.Keys | Sort-Object)) {
            $hex = ([string]$script:Colors[$k]).Trim()
            $okKey = if ($k -like 'codex:*') { (-not $script:CodexLoaded) -or ($keepCodex -contains $k) } else { (-not $script:ProfilesLoaded) -or ($keep -contains $k) }
            if ($okKey -and $hex -match '^#[0-9A-Fa-f]{6}$') { $colorsOut[$k] = $hex.ToUpperInvariant() }
        }
        $qpOut = [ordered]@{}
        foreach ($k in ($script:QuotaPrefs.Keys | Sort-Object)) {
            $okKey = if ($k -like 'codex:*') { (-not $script:CodexLoaded) -or ($keepCodex -contains $k) } else { (-not $script:ProfilesLoaded) -or ($keep -contains $k) }
            if ($okKey) { $qpOut[$k] = [object[]]@($script:QuotaPrefs[$k] | ForEach-Object { [string]$_ }) }
        }
        $codexOut = @($script:CodexEnvs | ForEach-Object {
            [ordered]@{
                Name        = [string]$_.Name
                Desc        = [string]$_.Desc
                CodexHome   = [string]$_.CodexHome
                UserDataDir = [string]$_.UserDataDir
                Linked      = [bool]$_.Linked
            }
        })
        $orderOut = @(if ($script:ProfilesLoaded) { $script:Order | Where-Object { $keep -contains $_ } } else { $script:Order })
        $codexOrderOut = @(if ($script:CodexLoaded) { $script:CodexOrder | Where-Object { $keepCodex -contains $_ } } else { $script:CodexOrder })
        $out = [ordered]@{
            '__models__'        = $script:ModelLabels
            '__order__'         = [object[]]$orderOut
            '__badges__'        = $badgesOut
            '__badge_colors__'  = $badgeColorsOut
            '__colors__'        = $colorsOut
            '__quota_prefs__'   = $qpOut
            '__window_height__'  = $(if ($script:SavedHeight -gt 0) { [math]::Round($script:SavedHeight) } else { 0 })
            '__provider__'         = $script:Provider
            '__enabled_services__' = [object[]]$script:EnabledServices
            '__hub_accent__'       = [string]$script:HubAccent
            '__auto_check_updates__' = [bool]$script:AutoCheckUpdates
            '__update_check_at__'    = $(if ($script:UpdateCheckAt -gt [datetime]::MinValue) { $script:UpdateCheckAt.ToUniversalTime().ToString('o') } else { '' })
            '__codex_bin__'        = [string]$script:CodexBin
            '__codex_order__'   = [object[]]$codexOrderOut
            '__codex_envs__'    = [object[]]$codexOut
        }
        foreach ($k in $script:Info.Keys) {
            $okKey = if ($k -like 'codex:*') { (-not $script:CodexLoaded) -or ($keepCodex -contains $k) } else { (-not $script:ProfilesLoaded) -or ($keep -contains $k) }
            if ($okKey) { $out[$k] = $script:Info[$k] }
        }
        New-Item -ItemType Directory -Force (Split-Path $script:CacheFile) | Out-Null
        [IO.File]::WriteAllText($script:CacheFile, ($out | ConvertTo-Json -Depth 6), (New-Object Text.UTF8Encoding($false)))
    } catch {}
}

function Get-QuotaPrefs([string]$id) {
    if ($script:QuotaPrefs.ContainsKey($id)) { return @($script:QuotaPrefs[$id]) }
    if ($id -like 'codex:*') { return @($script:DefaultCodexQuotaIds) }
    return @($script:DefaultQuotaIds)
}

function Format-Left([TimeSpan]$span) {
    if ($span.TotalMinutes -lt 1) { return 'меньше минуты' }
    if ($span.TotalHours -lt 1) { return "$([int][math]::Floor($span.TotalMinutes)) мин" }
    if ($span.TotalDays -lt 1) {
        $h = [int][math]::Floor($span.TotalHours)
        if ($span.Minutes) { return "$h ч $($span.Minutes) мин" } else { return "$h ч" }
    }
    $d = [int][math]::Floor($span.TotalDays)
    if ($span.Hours) { return "$d д $($span.Hours) ч" } else { return "$d д" }
}

# Строки лимитов для карточки с учётом настроек видимости полос аккаунта
function Get-QuotaRows([string]$id, $inf, [bool]$live) {
    $rows = @()
    if (-not $inf -or -not $inf.Groups) { return $rows }
    $prefs = Get-QuotaPrefs $id
    if (-not $prefs.Count) { return $rows }

    $allGroups = @($inf.Groups)
    $hasIds = @($allGroups | Where-Object { $_.PSObject.Properties['Id'] -and $_.Id }).Count -gt 0
    $selected = if ($hasIds) {
        @($allGroups | Where-Object { $prefs -contains [string]$_.Id })
    } else {
        @($allGroups | Where-Object {
            $lbl = [string]$_.Label
            if ($lbl -match 'Gemini' -and $lbl -match 'Claude|GPT') { ($prefs -contains 'gemini-5h') -or ($prefs -contains '3p-5h') }
            elseif ($lbl -match 'Gemini') { $prefs -contains 'gemini-5h' }
            else { $prefs -contains '3p-5h' }
        })
    }

    $inv = [Globalization.CultureInfo]::InvariantCulture
    $at = [datetime]::MinValue
    try { $at = [datetime]::Parse([string]$inf.At, $inv, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime() } catch {}
    foreach ($g in $selected) {
        $frac = [double]$g.Fraction
        $reset = $null
        if ($g.Reset) { try { $reset = [datetime]::Parse([string]$g.Reset, $inv, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime() } catch {} }
        $tip = if ($g.Families) { [string]$g.Families } else { [string]$g.Label }
        if ($reset -and $reset -le (Get-Date)) {
            # время сброса уже прошло: лимит восстановлен, точное значение будет при следующем запуске
            $frac = 1.0; $text = '100% · сброшен'; $tip += "`nЛимит уже сброшен"
        } else {
            $pct = [int][math]::Floor($frac * 100)
            $text = "$pct%"
            if ($reset) { $text += " · $(Format-Left ($reset - (Get-Date)))"; $tip += "`nСброс в $($reset.ToString('HH:mm, d MMM'))" }
        }
        if (-not $live -and $at -gt [datetime]::MinValue) { $tip += "`nДанные на $($at.ToString('HH:mm, d MMM')), аккаунт не запущен" }
        $color = if ($frac -ge 0.5) { '#22BC88' } elseif ($frac -ge 0.2) { '#EABA34' } else { '#DD7A50' }
        $rows += [pscustomobject]@{ Id = [string]$g.Id; Label = [string]$g.Label; Frac = $frac; Text = $text; Tip = $tip; Color = $color; Live = $live }
    }
    # всегда в одном порядке, как в Antigravity: сначала недельный лимит, затем 5-часовой
    $rankMap = @{ 'gemini-weekly' = 0; 'gemini-5h' = 1; '3p-weekly' = 2; '3p-5h' = 3 }
    $ix = 0
    return @($rows | ForEach-Object { $ix++; [pscustomobject]@{ Row = $_; Rank = $(if ($rankMap.ContainsKey([string]$_.Id)) { $rankMap[[string]$_.Id] } else { 50 }); Ix = $ix } } | Sort-Object Rank, Ix | ForEach-Object { $_.Row })
}

function Show-Toast([string]$text, [switch]$IsError) {
    $ToastText.Text = $text
    if ($IsError) {
        $Toast.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#3E2B24'))
        $Toast.BorderBrush = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#DD7A50'))
        $script:ToastUntil = (Get-Date).AddSeconds(8)
    } else {
        $Toast.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#292927'))
        $Toast.BorderBrush = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#292927'))
        $script:ToastUntil = (Get-Date).AddSeconds(4)
    }
    $Toast.Visibility = 'Visible'
    $anim = New-Object Windows.Media.Animation.DoubleAnimation(0, 1, [TimeSpan]::FromMilliseconds(160))
    $Toast.BeginAnimation([Windows.UIElement]::OpacityProperty, $anim)
}

# --- данные профилей -------------------------------------------------------------
function Load-Profiles {
    $list = @()
    if (Test-Path $script:ProfilesDir) {
        foreach ($d in (Get-ChildItem $script:ProfilesDir -Directory -ErrorAction SilentlyContinue | Sort-Object Name)) {
            $metaFile = Join-Path $d.FullName 'profile.json'
            if (-not (Test-Path $metaFile)) { continue }
            $desc = ''
            try { $meta = Read-TextUtf8 $metaFile | ConvertFrom-Json; $desc = [string]$meta.description } catch {}
            $tokenFile = Join-Path $d.FullName 'home\.gemini\jetski-standalone-oauth-token'
            $hasToken = Test-Path $tokenFile
            $list += [pscustomobject]@{
                Name     = $d.Name
                Dir      = $d.FullName
                Desc     = $desc
                HasToken = $hasToken
                Email    = $(if ($hasToken) { Get-TokenEmail $tokenFile } else { '' })
                Needle   = (Join-Path $d.FullName 'data').ToLowerInvariant()
            }
        }
    }
    $script:Profiles = $list
    $script:ProfilesLoaded = $true
}

# --- Codex: авторизация, обнаружение и профили ----------------------------------
function Get-CodexAuthInfo([string]$codexHome) {
    $res = [pscustomobject]@{ HasAuth = $false; Email = ''; Name = ''; Plan = ''; Mode = '' }
    if (-not $codexHome) { return $res }
    $authFile = Join-Path $codexHome 'auth.json'
    if (-not (Test-Path $authFile)) { return $res }
    try {
        $j = Read-TextUtf8 $authFile | ConvertFrom-Json
        if ($j.PSObject.Properties['auth_mode'] -and $j.auth_mode) { $res.Mode = [string]$j.auth_mode }
        $idTok = ''
        if ($j.PSObject.Properties['tokens'] -and $j.tokens) {
            if ($j.tokens.PSObject.Properties['id_token'] -and $j.tokens.id_token) { $idTok = [string]$j.tokens.id_token; $res.HasAuth = $true }
            if ($j.tokens.PSObject.Properties['access_token'] -and $j.tokens.access_token) { $res.HasAuth = $true }
            if ($j.tokens.PSObject.Properties['refresh_token'] -and $j.tokens.refresh_token) { $res.HasAuth = $true }
        }
        if ($j.PSObject.Properties['OPENAI_API_KEY'] -and $j.OPENAI_API_KEY) {
            $res.HasAuth = $true
            if (-not $res.Plan) { $res.Plan = 'API' }
        }
        if ($idTok -and $idTok.Contains('.')) {
            $payload = $idTok.Split('.')[1].Replace('-', '+').Replace('_', '/')
            while ($payload.Length % 4) { $payload += '=' }
            $claims = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payload)) | ConvertFrom-Json
            if ($claims.PSObject.Properties['email'] -and $claims.email) { $res.Email = [string]$claims.email }
            if ($claims.PSObject.Properties['name'] -and $claims.name) { $res.Name = [string]$claims.name }
            $authClaim = $claims.PSObject.Properties['https://api.openai.com/auth']
            if ($authClaim -and $authClaim.Value -and $authClaim.Value.PSObject.Properties['chatgpt_plan_type']) {
                $pt = ([string]$authClaim.Value.chatgpt_plan_type).Trim()
                if ($pt) { $res.Plan = (Get-Culture).TextInfo.ToTitleCase($pt.ToLowerInvariant()) }
            }
        }
    } catch {}
    return $res
}

function Resolve-CodexFolder([string]$rawPath) {
    $p = ([string]$rawPath).Trim().Trim('"')
    if (-not $p) { return $null }
    try { $p = [IO.Path]::GetFullPath($p) } catch {}
    $codexHome = $p
    $userData = ''
    if (Test-Path $p) {
        if ((Test-Path (Join-Path $p 'auth.json')) -or (Test-Path (Join-Path $p 'config.toml')) -or (Test-Path (Join-Path $p 'sessions'))) {
            $codexHome = $p
            $parentUd = Join-Path (Split-Path $p -Parent) 'user-data'
            $innerUd = Join-Path $p 'user-data'
            if (Test-Path $parentUd) { $userData = $parentUd }
            elseif (Test-Path $innerUd) { $userData = $innerUd }
        } elseif (Test-Path (Join-Path $p 'codex-home')) {
            $codexHome = Join-Path $p 'codex-home'
            $ud = Join-Path $p 'user-data'
            if (Test-Path $ud) { $userData = $ud }
        } elseif (Test-Path (Join-Path $p '.codex')) {
            $codexHome = Join-Path $p '.codex'
            $ud = Join-Path $p 'user-data'
            if (Test-Path $ud) { $userData = $ud }
        } elseif (Test-Path (Join-Path $p 'home\.codex')) {
            $codexHome = Join-Path $p 'home\.codex'
            $ud = Join-Path $p 'codex-userdata'
            if (Test-Path $ud) { $userData = $ud }
        }
    }
    return [pscustomobject]@{
        InputPath   = $p
        Exists      = (Test-Path $codexHome)
        CodexHome   = $codexHome
        UserDataDir = $userData
        Auth        = (Get-CodexAuthInfo $codexHome)
    }
}

function Resolve-CodexApp([switch]$Refresh) {
    if (-not $Refresh -and $script:CodexApp) { return $script:CodexApp }
    $custom = if ($script:CodexBin) { $script:CodexBin } else { $env:CODEX_BIN }
    if ($custom -and (Test-Path $custom)) {
        $script:CodexApp = [pscustomobject]@{ Mode = 'exe'; Exe = $custom; AliasExe = ''; Pfn = ''; AppId = ''; Desc = "Указан вручную: $custom" }
        return $script:CodexApp
    }
    $exeCandidates = @(
        (Join-Path $env:LOCALAPPDATA 'Programs\Codex\Codex.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\OpenAI Codex\Codex.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\OpenAI\Codex\Codex.exe'),
        (Join-Path $env:ProgramFiles 'Codex\Codex.exe'),
        (Join-Path $env:ProgramFiles 'OpenAI\Codex\Codex.exe')
    )
    foreach ($c in $exeCandidates) {
        if ($c -and (Test-Path $c)) {
            $script:CodexApp = [pscustomobject]@{ Mode = 'exe'; Exe = $c; AliasExe = ''; Pfn = ''; AppId = ''; Desc = "Найдено приложение: $c" }
            return $script:CodexApp
        }
    }
    try {
        # Пропускаем framework/resource-пакеты (например OpenAI.CodexPrimaryRuntime.*), ищем основной пакет приложения
        $pkgs = @(Get-AppxPackage -Name '*OpenAI.Codex*' -ErrorAction SilentlyContinue |
            Where-Object { $_.InstallLocation -and -not $_.IsFramework -and -not $_.IsResourcePackage } |
            Sort-Object @{ Expression = { $_.Name -ieq 'OpenAI.Codex' }; Descending = $true },
                        @{ Expression = { try { [version]$_.Version } catch { [version]'0.0' } }; Descending = $true })
        foreach ($pkg in $pkgs) {
            $manifestPath = Join-Path $pkg.InstallLocation 'AppxManifest.xml'
            if (-not (Test-Path $manifestPath)) { continue }
            $appId = ''
            $relExe = ''
            $aliasName = ''
            try {
                [xml]$mx = Read-TextUtf8 $manifestPath
                $apps = @($mx.Package.Applications.Application | Where-Object { $_ })
                if (-not $apps.Count) { continue }
                $appNode = $apps | Where-Object { $_.Id -ieq 'App' } | Select-Object -First 1
                if (-not $appNode) {
                    $appNode = $apps | Where-Object { $_.VisualElements.AppListEntry -ine 'none' -and $_.Executable } | Select-Object -First 1
                }
                if (-not $appNode) { $appNode = $apps | Where-Object { $_.Executable } | Select-Object -First 1 }
                if (-not $appNode) { continue }
                $appId = if ($appNode.Id) { [string]$appNode.Id } else { 'App' }
                if ($appNode.Executable) { $relExe = ([string]$appNode.Executable) -replace '/', '\' }
                $aliasNode = $appNode.SelectSingleNode(".//*[local-name()='Extension' and @Category='windows.appExecutionAlias']//*[local-name()='ExecutionAlias']")
                if ($aliasNode) { $aliasName = [string]$aliasNode.GetAttribute('Alias') }
            } catch { continue }

            $msixCands = @()
            if ($relExe) {
                try { $msixCands += [IO.Path]::GetFullPath((Join-Path $pkg.InstallLocation $relExe)) }
                catch { $msixCands += (Join-Path $pkg.InstallLocation $relExe) }
            }
            $msixCands += @(
                (Join-Path $pkg.InstallLocation 'app\ChatGPT.exe'),
                (Join-Path $pkg.InstallLocation 'ChatGPT.exe'),
                (Join-Path $pkg.InstallLocation 'app\Codex.exe'),
                (Join-Path $pkg.InstallLocation 'Codex.exe')
            )
            $msixExe = $msixCands | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
            if (-not $msixExe -and $relExe) { $msixExe = Join-Path $pkg.InstallLocation $relExe }

            $aliasExe = ''
            if ($aliasName) {
                $aliasCands = @(
                    (Join-Path $env:LOCALAPPDATA "Microsoft\WindowsApps\$($pkg.PackageFamilyName)\$aliasName"),
                    (Join-Path $env:LOCALAPPDATA "Microsoft\WindowsApps\$aliasName")
                )
                $foundAlias = $aliasCands | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
                if ($foundAlias) { $aliasExe = [string]$foundAlias }
            }

            $desc = if ($aliasName) { "Microsoft Store (MSIX): $($pkg.PackageFamilyName) ($aliasName)" } else { "Microsoft Store (MSIX): $($pkg.PackageFamilyName)" }
            $script:CodexApp = [pscustomobject]@{
                Mode     = 'msix'
                Exe      = [string]$msixExe
                AliasExe = $aliasExe
                Pfn      = [string]$pkg.PackageFamilyName
                AppId    = $appId
                Desc     = $desc
            }
            return $script:CodexApp
        }
    } catch {}
    $aliasFallbacks = @()
    $winAppsDir = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps'
    if (Test-Path $winAppsDir) {
        foreach ($d in @(Get-ChildItem $winAppsDir -Directory -Filter 'OpenAI.Codex_*' -ErrorAction SilentlyContinue)) {
            $aliasFallbacks += (Join-Path $d.FullName 'chatgpt-desktop.exe')
            $aliasFallbacks += (Join-Path $d.FullName 'Codex.exe')
        }
    }
    $aliasFallbacks += @(
        (Join-Path $winAppsDir 'Codex.exe'),
        (Join-Path $winAppsDir 'chatgpt-desktop.exe')
    )
    foreach ($alias in $aliasFallbacks) {
        if ($alias -and (Test-Path $alias)) {
            $script:CodexApp = [pscustomobject]@{ Mode = 'exe'; Exe = $alias; AliasExe = ''; Pfn = ''; AppId = ''; Desc = "App Alias: $alias" }
            return $script:CodexApp
        }
    }
    $script:CodexApp = $null
    return $null
}

function Load-CodexEnvs {
    $list = @()
    $mainHome = Join-Path $env:USERPROFILE '.codex'
    $mainAuth = Get-CodexAuthInfo $mainHome
    $mainTitle = if ($mainAuth.Name) { $mainAuth.Name } elseif ($mainAuth.Email) { $mainAuth.Email } else { 'Основной Codex' }
    $list += [pscustomobject]@{
        Id          = 'codex:__main__'
        Name        = 'Основной'
        Title       = $mainTitle
        Desc        = ''
        CodexHome   = $mainHome
        UserDataDir = ''
        Needle      = ''
        HasAuth     = $mainAuth.HasAuth
        Email       = $mainAuth.Email
        Plan        = $mainAuth.Plan
        IsMain      = $true
        Linked      = $false
        Missing     = (-not (Test-Path $mainHome))
    }

    $seenNames = @{}
    foreach ($e in @($script:CodexEnvs)) {
        if (-not $e -or -not $e.Name) { continue }
        $nm = [string]$e.Name
        if ($seenNames.ContainsKey($nm.ToLowerInvariant())) { continue }
        $seenNames[$nm.ToLowerInvariant()] = $true
        $ch = [string]$e.CodexHome
        $ud = [string]$e.UserDataDir
        if (-not $ud) { $ud = Join-Path $script:CodexUserDataRoot $nm }
        try { $ud = [IO.Path]::GetFullPath($ud).TrimEnd('\') } catch { $ud = $ud.TrimEnd('\') }
        $auth = Get-CodexAuthInfo $ch
        $list += [pscustomobject]@{
            Id          = "codex:$nm"
            Name        = $nm
            Title       = $nm
            Desc        = [string]$e.Desc
            CodexHome   = $ch
            UserDataDir = $ud
            Needle      = $ud.ToLowerInvariant()
            HasAuth     = $auth.HasAuth
            Email       = $auth.Email
            Plan        = $auth.Plan
            IsMain      = $false
            Linked      = [bool]$e.Linked
            Missing     = (-not (Test-Path $ch))
        }
    }

    if (Test-Path $script:CodexProfilesDir) {
        foreach ($d in (Get-ChildItem $script:CodexProfilesDir -Directory -ErrorAction SilentlyContinue | Sort-Object Name)) {
            if ($seenNames.ContainsKey($d.Name.ToLowerInvariant())) { continue }
            $ch = Join-Path $d.FullName 'codex-home'
            if (-not (Test-Path $ch)) {
                if (Test-Path (Join-Path $d.FullName 'auth.json')) { $ch = $d.FullName } else { continue }
            }
            $ud = Join-Path $d.FullName 'user-data'
            try { $ud = [IO.Path]::GetFullPath($ud).TrimEnd('\') } catch { $ud = $ud.TrimEnd('\') }
            $auth = Get-CodexAuthInfo $ch
            $seenNames[$d.Name.ToLowerInvariant()] = $true
            $list += [pscustomobject]@{
                Id          = "codex:$($d.Name)"
                Name        = $d.Name
                Title       = $d.Name
                Desc        = ''
                CodexHome   = $ch
                UserDataDir = $ud
                Needle      = $ud.ToLowerInvariant()
                HasAuth     = $auth.HasAuth
                Email       = $auth.Email
                Plan        = $auth.Plan
                IsMain      = $false
                Linked      = $false
                Missing     = $false
            }
        }
    }
    $script:CodexRuntime = $list
    $script:CodexLoaded = $true
}

# Верхние процессы Antigravity (без --type=), их language server и процессы Codex. Выполняется в фоне.
$StatusScript = {
    $all = @(Get-CimInstance Win32_Process -Filter "Name='Antigravity.exe' OR Name='language_server.exe' OR Name='Codex.exe' OR Name='ChatGPT.exe'" -Property ProcessId, ParentProcessId, Name, CommandLine, ExecutablePath)
    $tops = @($all | Where-Object { $_.Name -eq 'Antigravity.exe' -and $_.CommandLine -and $_.CommandLine -notmatch '--type=' } |
        ForEach-Object { [pscustomobject]@{ Id = [int]$_.ProcessId; Cmd = [string]$_.CommandLine } })
    $topIds = @($tops | ForEach-Object { $_.Id })
    $parents = @{}
    foreach ($p in $all) { $parents[[int]$p.ProcessId] = [int]$p.ParentProcessId }
    $ls = foreach ($p in ($all | Where-Object { $_.Name -eq 'language_server.exe' -and $_.CommandLine })) {
        $m = [regex]::Match($p.CommandLine, '--csrf_token[= ](\S+)')
        $csrf = if ($m.Success) { $m.Groups[1].Value } else { '' }
        # поднимаемся по родителям до верхнего окна Antigravity, чтобы понять, чей это сервер
        $cur = [int]$p.ParentProcessId; $top = 0
        for ($i = 0; $i -lt 6 -and $cur; $i++) {
            if ($topIds -contains $cur) { $top = $cur; break }
            $cur = $parents[$cur]
        }
        if ($top) { [pscustomobject]@{ Pid = [int]$p.ProcessId; Top = $top; Csrf = $csrf } }
    }
    $codexParentIds = @($all | Where-Object { $_.Name -ieq 'ChatGPT.exe' -or $_.Name -ieq 'Codex.exe' } | ForEach-Object { [int]$_.ProcessId })
    $codexTops = @($all | Where-Object {
        if ($_.Name -ine 'Codex.exe' -and $_.Name -ine 'ChatGPT.exe') { return $false }
        $cmd = [string]$_.CommandLine
        $exePath = [string]$_.ExecutablePath
        if ($cmd -and ($cmd -match '--type=' -or $cmd -match '--open-skydive')) { return $false }
        # Отсекаем Rust CLI backend (app\resources\codex.exe, app-server и др.), чтобы он не путался с окном Codex Desktop
        if ($_.Name -ieq 'Codex.exe') {
            if ($exePath -match '(?i)\\(resources|vendor|\.codex|node_modules|cargo\\bin|npm)\\codex\.exe$') { return $false }
            if ($cmd -match '(?i)(^|\s)(app-server|mcp-server|mcp|exec|login|logout|apply|resume|sandbox)(\s|$)') { return $false }
            if ($codexParentIds -contains [int]$_.ParentProcessId) { return $false }
        }
        return $true
    } | ForEach-Object { [pscustomobject]@{ Id = [int]$_.ProcessId; Name = [string]$_.Name; Cmd = [string]$_.CommandLine; Path = [string]$_.ExecutablePath } })
    [pscustomobject]@{ Tops = $tops; Ls = @($ls); CodexTops = $codexTops }
}

# Почта, тариф и лимиты через локальный API language server (GetUserStatus + RetrieveUserQuotaSummary). Выполняется в фоне.
$QuotaScript = {
    param($targets)
    $body = [Text.Encoding]::UTF8.GetBytes('{"metadata":{"ideName":"antigravity","extensionName":"antigravity","locale":"en"}}')
    function Invoke-LsRpc([int]$port, [string]$csrf, [string]$method) {
        try {
            $req = [Net.HttpWebRequest]::Create("http://127.0.0.1:$port/exa.language_server_pb.LanguageServerService/$method")
            $req.Method = 'POST'; $req.ContentType = 'application/json'; $req.Proxy = $null
            $req.Timeout = 5000; $req.ReadWriteTimeout = 5000
            $req.Headers.Add('X-Codeium-Csrf-Token', $csrf)
            $req.Headers.Add('Connect-Protocol-Version', '1')
            $req.ContentLength = $body.Length
            $st = $req.GetRequestStream(); $st.Write($body, 0, $body.Length); $st.Close()
            $resp = $req.GetResponse()
            $sr = New-Object IO.StreamReader($resp.GetResponseStream(), [Text.Encoding]::UTF8)
            $txt = $sr.ReadToEnd(); $sr.Close(); $resp.Close()
            return $txt
        } catch { return $null }
    }
    $orderRank = @{ 'gemini-weekly' = 0; 'gemini-5h' = 1; '3p-weekly' = 2; '3p-5h' = 3 }
    foreach ($t in $targets) {
        $txt = $null; $used = 0
        if ($t.Port) { $txt = Invoke-LsRpc $t.Port $t.Csrf 'GetUserStatus'; if ($txt) { $used = $t.Port } }
        if (-not $txt) {
            $ports = @(Get-NetTCPConnection -OwningProcess $t.Pid -State Listen -ErrorAction SilentlyContinue |
                Select-Object -ExpandProperty LocalPort | Sort-Object -Unique)
            foreach ($p in $ports) { $txt = Invoke-LsRpc $p $t.Csrf 'GetUserStatus'; if ($txt) { $used = $p; break } }
        }
        if (-not $txt) { [pscustomobject]@{ Key = $t.Key; Pid = $t.Pid; Ok = $false }; continue }
        try { $us = ($txt | ConvertFrom-Json).userStatus } catch { [pscustomobject]@{ Key = $t.Key; Pid = $t.Pid; Ok = $false }; continue }
        if (-not $us) { [pscustomobject]@{ Key = $t.Key; Pid = $t.Pid; Ok = $false }; continue }

        # пробуем получить детальные 4 бакета (5ч + недельные для Google и не-Google)
        $groups = @()
        $sumTxt = Invoke-LsRpc $used $t.Csrf 'RetrieveUserQuotaSummary'
        if ($sumTxt) {
            try {
                $sum = ($sumTxt | ConvertFrom-Json).response
                if ($sum -and $sum.groups) {
                    $groups = @(foreach ($grp in @($sum.groups)) {
                        $modelsDesc = ([string]$grp.description -replace '^Models within this group:\s*', '').Trim()
                        foreach ($b in @($grp.buckets)) {
                            $bid = [string]$b.bucketId
                            $isWeekly = ($b.window -eq 'weekly' -or $bid -like '*weekly*')
                            $isGoogle = ($bid -like 'gemini*' -or [string]$grp.displayName -match 'Gemini|Google')
                            if (-not $bid) { $bid = "$(if ($isGoogle) { 'gemini' } else { '3p' })-$(if ($isWeekly) { 'weekly' } else { '5h' })" }
                            $label = switch ($bid) {
                                'gemini-5h'     { 'Google · 5 ч' }
                                'gemini-weekly' { 'Google · нед.' }
                                '3p-5h'         { 'Не-Google · 5 ч' }
                                '3p-weekly'     { 'Не-Google · нед.' }
                                default         { [string]$grp.displayName }
                            }
                            $winText = if ($isWeekly) { 'Недельный лимит' } else { '5-часовой лимит' }
                            $fam = if ($modelsDesc) { "$winText · $modelsDesc" } else { "$winText · $($grp.displayName)" }
                            $frac = 0.0
                            if ($b.PSObject.Properties['remainingFraction']) { $frac = [double]$b.remainingFraction }
                            $rank = if ($orderRank.ContainsKey($bid)) { $orderRank[$bid] } else { 99 }
                            [pscustomobject]@{
                                Id       = $bid
                                Label    = $label
                                Families = $fam
                                Fraction = $frac
                                Reset    = [string]$b.resetTime
                                Rank     = $rank
                            }
                        }
                    })
                    $groups = @($groups | Sort-Object Rank, Label | Select-Object Id, Label, Families, Fraction, Reset)
                }
            } catch {}
        }

        if (-not $groups.Count) {
            # запасной вариант: модели с общим пулом лимита из GetUserStatus
            $models = @(foreach ($c in @($us.cascadeModelConfigData.clientModelConfigs)) {
                $q = $c.quotaInfo
                if (-not $q -or -not $q.PSObject.Properties['resetTime']) { continue }
                $family = ([string]$c.label -replace '\s*\(.*$', '').Trim()
                $frac = 0.0
                if ($q.PSObject.Properties['remainingFraction']) { $frac = [double]$q.remainingFraction }
                [pscustomobject]@{ Family = $family; Brand = ($family -split ' ')[0]; Fraction = $frac; Reset = [string]$q.resetTime }
            })
            $groups = @(foreach ($g in @($models | Group-Object { '{0}|{1}' -f $_.Fraction, $_.Reset })) {
                $first = $g.Group[0]
                [pscustomobject]@{
                    Id       = ''
                    Label    = (@($g.Group | ForEach-Object { $_.Brand } | Sort-Object -Unique) -join ' · ')
                    Families = (@($g.Group | ForEach-Object { $_.Family } | Sort-Object -Unique) -join ', ')
                    Fraction = $first.Fraction
                    Reset    = $first.Reset
                }
            })
            $dups = @($groups | Group-Object Label | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name })
            foreach ($g in $groups) { if ($dups -contains $g.Label) { $g.Label = $g.Families } }
            $groups = @($groups | Sort-Object Label | Select-Object Id, Label, Families, Fraction, Reset)
        }

        $labels = @{}
        foreach ($c in @($us.cascadeModelConfigData.clientModelConfigs)) {
            if ($c.modelOrAlias.model -and $c.label) { $labels[[string]$c.modelOrAlias.model] = [string]$c.label }
        }

        $email = [string]$us.email
        $plan = [string]$us.planStatus.planInfo.planName
        if (-not $plan -and $us.userTier -and $us.userTier.name) {
            $tn = [string]$us.userTier.name
            if ($tn -match '\b(Ultra|Pro|Enterprise|Team|Free)\b') { $plan = $Matches[1] }
        }
        # пока language server не подгрузил аккаунт, пустой ответ не должен затирать кеш
        if (-not $email -and -not $plan -and -not $groups.Count) {
            [pscustomobject]@{ Key = $t.Key; Pid = $t.Pid; Ok = $false }; continue
        }

        [pscustomobject]@{
            Key = $t.Key; Pid = $t.Pid; Port = $used; Ok = $true; Models = $labels
            Info = [pscustomobject]@{
                Email  = $email
                Name   = [string]$us.name
                Plan   = $plan
                Groups = @($groups)
                At     = (Get-Date).ToUniversalTime().ToString('o')
            }
        }
    }
}

function Start-QuotaQuery {
    if (-not (Test-ServiceEnabled 'gemini')) { return }
    if ($script:QuotaAsync) { return }
    $script:QuotaAt = Get-Date
    $targets = @(foreach ($k in @($script:LsByKey.Keys)) {
        $l = $script:LsByKey[$k]
        [pscustomobject]@{ Key = $k; Pid = $l.Pid; Csrf = $l.Csrf; Port = $script:LsPorts[[int]$l.Pid] }
    })
    if (-not $targets.Count) { return }
    $ps = [powershell]::Create()
    [void]$ps.AddScript($QuotaScript).AddArgument($targets)
    $script:QuotaPS = $ps
    $script:QuotaAsync = $ps.BeginInvoke()
}

function Apply-Quota($results) {
    $changed = $false
    foreach ($r in @($results)) {
        if (-not $r -or -not $r.Ok) { continue }
        $script:LsPorts[[int]$r.Pid] = [int]$r.Port
        $script:Info[[string]$r.Key] = $r.Info
        if ($r.Models) { foreach ($k in $r.Models.Keys) { $script:ModelLabels[$k] = $r.Models[$k] } }
        $changed = $true
    }
    if ($changed) { Save-Cache; Render }
}

# Нужно ли обновить лимиты: у запущенного аккаунта нет данных, старый формат без Id или они старше минуты
function Test-QuotaStale {
    foreach ($k in @($script:LsByKey.Keys)) {
        $inf = $script:Info[$k]
        if (-not $inf -or (-not $inf.Email -and -not $inf.Plan -and -not @($inf.Groups).Count)) { return $true }
        $gs = @($inf.Groups)
        if ($gs.Count -gt 0 -and -not ($gs[0].PSObject.Properties['Id'] -and $gs[0].Id)) { return $true }
        try {
            $at = [datetime]::Parse([string]$inf.At, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
            if (((Get-Date).ToUniversalTime() - $at.ToUniversalTime()).TotalSeconds -gt 60) { return $true }
        } catch { return $true }
    }
    return $false
}

# --- Codex: лимиты (живой запрос через codex app-server + офлайн-фолбэк из хвоста .jsonl) ---
function Get-CodexCliExe {
    $app = Resolve-CodexApp
    $cands = @()
    if ($app -and $app.Exe) {
        $dir = Split-Path $app.Exe -Parent
        if ($dir) {
            $cands += (Join-Path $dir 'resources\codex.exe')
            $cands += (Join-Path (Split-Path $dir -Parent) 'app\resources\codex.exe')
        }
    }
    try {
        $pkg = Get-AppxPackage -Name 'OpenAI.Codex' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($pkg -and $pkg.InstallLocation) {
            $cands += (Join-Path $pkg.InstallLocation 'app\resources\codex.exe')
        }
    } catch {}
    $cmd = Get-Command codex.exe -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source) { $cands += $cmd.Source }
    return ($cands | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1)
}

function Convert-CodexRateLimits($rl) {
    $groups = @()
    if (-not $rl) { return $groups }
    $epoch = [datetime]'1970-01-01T00:00:00Z'
    foreach ($slot in @('primary', 'secondary')) {
        if (-not ($rl.PSObject.Properties[$slot] -and $rl.$slot)) { continue }
        $w = $rl.$slot
        $used = $null
        if ($w.PSObject.Properties['usedPercent'] -and $null -ne $w.usedPercent) { $used = [double]$w.usedPercent }
        elseif ($w.PSObject.Properties['used_percent'] -and $null -ne $w.used_percent) { $used = [double]$w.used_percent }
        if ($null -eq $used) { continue }

        $mins = 0
        if ($w.PSObject.Properties['windowDurationMins'] -and $w.windowDurationMins) { $mins = [int]$w.windowDurationMins }
        elseif ($w.PSObject.Properties['window_minutes'] -and $w.window_minutes) { $mins = [int]$w.window_minutes }

        $resAt = 0.0
        if ($w.PSObject.Properties['resetsAt'] -and $w.resetsAt) { $resAt = [double]$w.resetsAt }
        elseif ($w.PSObject.Properties['resets_at'] -and $w.resets_at) { $resAt = [double]$w.resets_at }

        $isWeekly = ($mins -ge 1440) -or ($mins -eq 0 -and $slot -eq 'secondary')
        $bid = if ($isWeekly) { 'codex-weekly' } else { 'codex-5h' }
        $label = if ($isWeekly) { 'Codex · нед.' } else { 'Codex · 5 ч' }
        $fam = if ($isWeekly) { 'Недельный лимит · Codex (GPT)' } else { '5-часовой лимит · Codex (GPT)' }
        $frac = [math]::Max(0.0, [math]::Min(1.0, (100.0 - $used) / 100.0))
        $resetIso = if ($resAt -gt 0) { $epoch.AddSeconds($resAt).ToUniversalTime().ToString('o') } else { '' }
        $groups += [pscustomobject]@{
            Id       = $bid
            Label    = $label
            Families = $fam
            Fraction = $frac
            Reset    = $resetIso
        }
    }
    return @($groups)
}

function Read-CodexLocalLimits([string]$codexHome) {
    if (-not $codexHome) { return $null }
    $sessDir = Join-Path $codexHome 'sessions'
    if (-not (Test-Path $sessDir)) { return $null }
    $files = @(Get-ChildItem $sessDir -Recurse -File -Filter '*.jsonl' -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 3)
    foreach ($f in $files) {
        $fs = $null
        try {
            $fs = [IO.File]::Open($f.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
            $pos = $fs.Length
            $maxScan = 4 * 1024 * 1024
            $scanned = 0
            while ($pos -gt 0 -and $scanned -lt $maxScan) {
                $step = [int][math]::Min($pos, 512 * 1024)
                $pos -= $step
                $scanned += $step
                [void]$fs.Seek($pos, [IO.SeekOrigin]::Begin)
                $buf = New-Object byte[] $step
                $read = $fs.Read($buf, 0, $step)
                if ($read -le 0) { break }
                $txt = [Text.Encoding]::UTF8.GetString($buf, 0, $read)
                $lines = $txt -split "`n"
                for ($i = $lines.Length - 1; $i -ge 0; $i--) {
                    $ln = $lines[$i]
                    if ($ln.Length -lt 40 -or $ln.Length -gt 65536) { continue }
                    if (-not ($ln.Contains('"rate_limits"') -and $ln.Contains('"token_count"'))) { continue }
                    try {
                        $obj = $ln | ConvertFrom-Json
                        $rl = $obj.payload.rate_limits
                        $groups = @(Convert-CodexRateLimits $rl)
                        if ($groups.Count -gt 0) {
                            $plan = ''
                            if ($rl.PSObject.Properties['plan_type'] -and $rl.plan_type) {
                                $plan = (Get-Culture).TextInfo.ToTitleCase(([string]$rl.plan_type).ToLowerInvariant())
                            }
                            $atIso = if ($obj.PSObject.Properties['timestamp'] -and $obj.timestamp) { [string]$obj.timestamp } else { $f.LastWriteTimeUtc.ToString('o') }
                            return [pscustomobject]@{ Groups = $groups; Plan = $plan; At = $atIso }
                        }
                    } catch {}
                }
            }
        } catch {}
        finally { if ($fs) { try { $fs.Close() } catch {} } }
    }
    return $null
}

function Seed-CodexLocalLimits {
    $changed = $false
    $inv = [Globalization.CultureInfo]::InvariantCulture
    foreach ($ce in @($script:CodexRuntime)) {
        if (-not $ce.HasAuth -or -not $ce.CodexHome) { continue }
        $loc = Read-CodexLocalLimits $ce.CodexHome
        if (-not $loc -or -not $loc.Groups.Count) { continue }
        $existing = $script:Info[$ce.Id]
        $useLocal = $true
        if ($existing -and $existing.At -and $existing.Groups -and @($existing.Groups).Count -gt 0) {
            try {
                $exAt = [datetime]::Parse([string]$existing.At, $inv, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
                $locAt = [datetime]::Parse([string]$loc.At, $inv, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
                if ($exAt -ge $locAt) { $useLocal = $false }
            } catch {}
        }
        if ($useLocal) {
            $plan = if ($loc.Plan) { $loc.Plan } else { [string]$ce.Plan }
            $script:Info[$ce.Id] = [pscustomobject]@{
                Email  = [string]$ce.Email
                Name   = [string]$ce.Title
                Plan   = $plan
                Groups = @($loc.Groups)
                At     = [string]$loc.At
            }
            $changed = $true
        }
    }
    if ($changed) { Save-Cache }
}

$CodexQuotaScript = {
    param($targets, [string]$codexCli)
    $epoch = [datetime]'1970-01-01T00:00:00Z'
    function Parse-RL($rl) {
        $groups = @()
        if (-not $rl) { return $groups }
        foreach ($slot in @('primary', 'secondary')) {
            if (-not ($rl.PSObject.Properties[$slot] -and $rl.$slot)) { continue }
            $w = $rl.$slot
            $used = $null
            if ($w.PSObject.Properties['usedPercent'] -and $null -ne $w.usedPercent) { $used = [double]$w.usedPercent }
            elseif ($w.PSObject.Properties['used_percent'] -and $null -ne $w.used_percent) { $used = [double]$w.used_percent }
            if ($null -eq $used) { continue }
            $mins = 0
            if ($w.PSObject.Properties['windowDurationMins'] -and $w.windowDurationMins) { $mins = [int]$w.windowDurationMins }
            elseif ($w.PSObject.Properties['window_minutes'] -and $w.window_minutes) { $mins = [int]$w.window_minutes }
            $resAt = 0.0
            if ($w.PSObject.Properties['resetsAt'] -and $w.resetsAt) { $resAt = [double]$w.resetsAt }
            elseif ($w.PSObject.Properties['resets_at'] -and $w.resets_at) { $resAt = [double]$w.resets_at }
            $isWeekly = ($mins -ge 1440) -or ($mins -eq 0 -and $slot -eq 'secondary')
            $bid = if ($isWeekly) { 'codex-weekly' } else { 'codex-5h' }
            $label = if ($isWeekly) { 'Codex · нед.' } else { 'Codex · 5 ч' }
            $fam = if ($isWeekly) { 'Недельный лимит · Codex (GPT)' } else { '5-часовой лимит · Codex (GPT)' }
            $frac = [math]::Max(0.0, [math]::Min(1.0, (100.0 - $used) / 100.0))
            $resetIso = if ($resAt -gt 0) { $epoch.AddSeconds($resAt).ToUniversalTime().ToString('o') } else { '' }
            $groups += [pscustomobject]@{ Id = $bid; Label = $label; Families = $fam; Fraction = $frac; Reset = $resetIso }
        }
        return @($groups)
    }

    foreach ($t in @($targets)) {
        $groups = @()
        $plan = [string]$t.Plan
        $atIso = ''
        $live = $false

        # 1. Пробуем живой RPC-запрос через codex.exe app-server (account/rateLimits/read)
        if ($codexCli -and (Test-Path $codexCli)) {
            $proc = $null
            try {
                $psi = New-Object System.Diagnostics.ProcessStartInfo
                $psi.FileName = $codexCli
                $psi.Arguments = 'app-server'
                $psi.UseShellExecute = $false
                $psi.CreateNoWindow = $true
                $psi.RedirectStandardInput = $true
                $psi.RedirectStandardOutput = $true
                $psi.RedirectStandardError = $true
                $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
                $psi.EnvironmentVariables['CODEX_HOME'] = [string]$t.CodexHome
                $proc = [System.Diagnostics.Process]::Start($psi)
                $reqs = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"multigravity","version":"1.0"}}}' + "`n" +
                        '{"jsonrpc":"2.0","method":"initialized","params":{}}' + "`n" +
                        '{"jsonrpc":"2.0","id":2,"method":"account/rateLimits/read","params":{}}' + "`n"
                $proc.StandardInput.Write($reqs)
                $proc.StandardInput.Flush()
                $deadline = (Get-Date).AddSeconds(7)
                while ((Get-Date) -lt $deadline) {
                    $rem = [int][math]::Max(50, ($deadline - (Get-Date)).TotalMilliseconds)
                    $task = $proc.StandardOutput.ReadLineAsync()
                    if (-not $task.Wait($rem)) { break }
                    $line = $task.Result
                    if ($null -eq $line) { break }
                    if (-not $line.Contains('"id":2') -and -not $line.Contains('"id": 2')) { continue }
                    try {
                        $resp = $line | ConvertFrom-Json
                        if ($resp.id -eq 2 -and $resp.result -and $resp.result.rateLimits) {
                            $rl = $resp.result.rateLimits
                            $groups = @(Parse-RL $rl)
                            if ($rl.PSObject.Properties['planType'] -and $rl.planType) {
                                $plan = (Get-Culture).TextInfo.ToTitleCase(([string]$rl.planType).ToLowerInvariant())
                            }
                            if ($groups.Count -gt 0) {
                                $atIso = (Get-Date).ToUniversalTime().ToString('o')
                                $live = $true
                            }
                        }
                    } catch {}
                    break
                }
            } catch {}
            finally {
                if ($proc) {
                    try { if (-not $proc.HasExited) { $proc.Kill() } } catch {}
                    try { $proc.Dispose() } catch {}
                }
            }
        }

        # 2. Офлайн-фолбэк: хвост последних .jsonl сессий в CODEX_HOME\sessions
        if (-not $groups.Count -and $t.CodexHome) {
            $sessDir = Join-Path $t.CodexHome 'sessions'
            if (Test-Path $sessDir) {
                $files = @(Get-ChildItem $sessDir -Recurse -File -Filter '*.jsonl' -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 3)
                foreach ($f in $files) {
                    $fs = $null
                    try {
                        $fs = [IO.File]::Open($f.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
                        $pos = $fs.Length; $scanned = 0
                        while ($pos -gt 0 -and $scanned -lt (4 * 1024 * 1024) -and -not $groups.Count) {
                            $step = [int][math]::Min($pos, 512 * 1024)
                            $pos -= $step; $scanned += $step
                            [void]$fs.Seek($pos, [IO.SeekOrigin]::Begin)
                            $buf = New-Object byte[] $step
                            $read = $fs.Read($buf, 0, $step)
                            if ($read -le 0) { break }
                            $lines = ([Text.Encoding]::UTF8.GetString($buf, 0, $read)) -split "`n"
                            for ($i = $lines.Length - 1; $i -ge 0; $i--) {
                                $ln = $lines[$i]
                                if ($ln.Length -lt 40 -or $ln.Length -gt 65536) { continue }
                                if (-not ($ln.Contains('"rate_limits"') -and $ln.Contains('"token_count"'))) { continue }
                                try {
                                    $obj = $ln | ConvertFrom-Json
                                    $rl = $obj.payload.rate_limits
                                    $gs = @(Parse-RL $rl)
                                    if ($gs.Count -gt 0) {
                                        $groups = $gs
                                        if ($rl.PSObject.Properties['plan_type'] -and $rl.plan_type) {
                                            $plan = (Get-Culture).TextInfo.ToTitleCase(([string]$rl.plan_type).ToLowerInvariant())
                                        }
                                        $atIso = if ($obj.PSObject.Properties['timestamp'] -and $obj.timestamp) { [string]$obj.timestamp } else { $f.LastWriteTimeUtc.ToString('o') }
                                        break
                                    }
                                } catch {}
                            }
                        }
                    } catch {}
                    finally { if ($fs) { try { $fs.Close() } catch {} } }
                    if ($groups.Count -gt 0) { break }
                }
            }
        }

        if (-not $groups.Count) {
            [pscustomobject]@{ Key = $t.Key; Ok = $false; Live = $false }
            continue
        }
        [pscustomobject]@{
            Key  = $t.Key
            Ok   = $true
            Live = $live
            Info = [pscustomobject]@{
                Email  = [string]$t.Email
                Name   = [string]$t.Name
                Plan   = $plan
                Groups = @($groups)
                At     = $atIso
            }
        }
    }
}

function Start-CodexQuotaQuery {
    if (-not (Test-ServiceEnabled 'codex')) { return }
    if ($script:CodexQuotaAsync) { return }
    $script:CodexQuotaAt = Get-Date
    $targets = @(foreach ($ce in @($script:CodexRuntime)) {
        if (-not $ce.HasAuth -or -not $ce.CodexHome -or -not (Test-Path $ce.CodexHome)) { continue }
        [pscustomobject]@{
            Key       = $ce.Id
            CodexHome = $ce.CodexHome
            Email     = $ce.Email
            Name      = $ce.Title
            Plan      = $ce.Plan
        }
    })
    if (-not $targets.Count) { return }
    $cli = Get-CodexCliExe
    $ps = [powershell]::Create()
    [void]$ps.AddScript($CodexQuotaScript).AddArgument($targets).AddArgument([string]$cli)
    $script:CodexQuotaPS = $ps
    $script:CodexQuotaAsync = $ps.BeginInvoke()
}

function Apply-CodexQuota($results) {
    $changed = $false
    foreach ($r in @($results)) {
        if (-not $r -or -not $r.Ok) { continue }
        $script:Info[[string]$r.Key] = $r.Info
        if ($r.Live) { $script:CodexQuotaLive[[string]$r.Key] = $true }
        $changed = $true
    }
    if ($changed) { Save-Cache; $script:LastSig = ''; Render }
}

function Test-CodexQuotaStale {
    foreach ($ce in @($script:CodexRuntime)) {
        if (-not $ce.HasAuth) { continue }
        $inf = $script:Info[$ce.Id]
        if (-not $inf -or -not $inf.Groups -or -not @($inf.Groups).Count) { return $true }
        $maxAge = if ((Get-State $ce.Id) -eq 'running') { 60 } else { 180 }
        try {
            $at = [datetime]::Parse([string]$inf.At, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
            if (((Get-Date).ToUniversalTime() - $at.ToUniversalTime()).TotalSeconds -gt $maxAge) { return $true }
        } catch { return $true }
    }
    return $false
}

# Новые версии Antigravity кладут csrfToken и порт в daemon\*.json вместо флага --csrf_token
function Get-DaemonInfo([string]$key, [int]$lsPid) {
    $agyDir = Get-AgyDir $key
    if (-not $agyDir) { return $null }
    $daemonDir = Join-Path $agyDir 'daemon'
    if (-not (Test-Path $daemonDir)) { return $null }
    $files = Get-ChildItem $daemonDir -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
    foreach ($f in $files) {
        try {
            $d = Read-TextUtf8 $f.FullName | ConvertFrom-Json
            if ([int]$d.pid -eq $lsPid -and $d.csrfToken) {
                return [pscustomobject]@{
                    Csrf = [string]$d.csrfToken
                    Port = if ($d.httpPort) { [int]$d.httpPort } else { 0 }
                }
            }
        } catch {}
    }
    return $null
}

function Start-StatusQuery {
    if ($script:StatusAsync) { return }
    $ps = [powershell]::Create()
    [void]$ps.AddScript($StatusScript)
    $script:StatusPS = $ps
    $script:StatusAsync = $ps.BeginInvoke()
}

function Apply-Status($status) {
    Load-Profiles
    Load-CodexEnvs
    $status = @($status)[0]
    $profLower = $script:ProfilesDir.ToLowerInvariant()
    $running = @{}
    $main = @()
    $keyByTop = @{}
    foreach ($t in @($status.Tops)) {
        if (-not $t) { continue }
        $c = ([string]$t.Cmd).ToLowerInvariant()
        if ($c.Contains($profLower)) {
            foreach ($p in $script:Profiles) { if ($c.Contains($p.Needle)) { $running[$p.Name] = [int]$t.Id; $keyByTop[[int]$t.Id] = $p.Name } }
        } else {
            $main += [int]$t.Id
            $keyByTop[[int]$t.Id] = '__main__'
        }
    }
    $script:Running = $running
    $script:MainPids = $main

    $codexRunning = @{}
    $codexMain = @()
    $codexOthers = @($script:CodexRuntime | Where-Object { -not $_.IsMain -and $_.Needle } | Sort-Object { $_.Needle.Length } -Descending)
    foreach ($ct in @($status.CodexTops)) {
        if (-not $ct) { continue }
        $cmdLower = ([string]$ct.Cmd).ToLowerInvariant()
        $pathLower = ([string]$ct.Path).ToLowerInvariant()
        $matched = $false
        foreach ($ce in $codexOthers) {
            $idx = $cmdLower.IndexOf($ce.Needle)
            if ($idx -ge 0) {
                $end = $idx + $ce.Needle.Length
                if ($end -ge $cmdLower.Length -or $cmdLower[$end] -in '"', ' ', '\', '/', "`t") {
                    $codexRunning[$ce.Id] = [int]$ct.Id
                    $matched = $true
                    break
                }
            }
        }
        if (-not $matched -and $cmdLower -notmatch '--user-data-dir=') {
            if ($ct.Name -ieq 'Codex.exe' -or $pathLower.Contains('openai.codex') -or $cmdLower.Contains('openai.codex') -or $cmdLower.Contains('chatgpt-desktop.exe')) {
                $codexMain += [int]$ct.Id
            }
        }
    }
    $script:CodexRunning = $codexRunning
    $script:CodexMainPids = $codexMain

    $lsByKey = @{}
    foreach ($l in @($status.Ls)) {
        if (-not $l) { continue }
        $key = $keyByTop[[int]$l.Top]
        if (-not $key) { continue }
        $csrf = [string]$l.Csrf
        $port = 0
        if (-not $csrf) {
            $di = Get-DaemonInfo $key ([int]$l.Pid)
            if ($di) {
                $csrf = $di.Csrf
                $port = $di.Port
                if ($port) { $script:LsPorts[[int]$l.Pid] = $port }
            }
        }
        if ($csrf -and (-not $lsByKey.ContainsKey($key) -or $port -gt 0)) {
            $lsByKey[$key] = [pscustomobject]@{ Pid = [int]$l.Pid; Top = [int]$l.Top; Csrf = $csrf }
        }
    }
    $script:LsByKey = $lsByKey

    # снимаем «запускается / останавливается», когда состояние подтвердилось или прошло время
    foreach ($id in @($script:Pending.Keys)) {
        $pend = $script:Pending[$id]
        if ($id -eq '__main__') { $isUp = $main.Count -gt 0 }
        elseif ($id -eq 'codex:__main__') { $isUp = $codexMain.Count -gt 0 }
        elseif ($id -like 'codex:*') { $isUp = $codexRunning.ContainsKey($id) }
        else { $isUp = $running.ContainsKey($id) }
        $age = ((Get-Date) - $pend.Since).TotalSeconds
        if ($pend.State -eq 'starting' -and ($isUp -or $age -gt 40)) { $script:Pending.Remove($id) }
        elseif ($pend.State -eq 'stopping' -and (-not $isUp -or $age -gt 30)) { $script:Pending.Remove($id) }
    }
    Render
}

function Get-State([string]$id) {
    if ($script:Pending.ContainsKey($id)) { return $script:Pending[$id].State }
    if ($id -eq '__main__') { if ($script:MainPids.Count -gt 0) { return 'running' } else { return 'stopped' } }
    if ($id -eq 'codex:__main__') { if ($script:CodexMainPids.Count -gt 0) { return 'running' } else { return 'stopped' } }
    if ($id -like 'codex:*') { if ($script:CodexRunning.ContainsKey($id)) { return 'running' } else { return 'stopped' } }
    if ($script:Running.ContainsKey($id)) { return 'running' }
    return 'stopped'
}

# --- отрисовка --------------------------------------------------------------------
function Get-AccountTitle([string]$id) {
    if ($id -eq '__main__') {
        $inf = $script:Info['__main__']
        if ($inf -and $inf.Name) { return [string]$inf.Name }
        if ($inf -and $inf.Email) { return [string]$inf.Email }
        return 'Основной'
    }
    if ($id -like 'codex:*') {
        $ce = $script:CodexRuntime | Where-Object { $_.Id -eq $id } | Select-Object -First 1
        if ($ce) { return $ce.Title }
        return $id.Substring(6)
    }
    return $id
}

function Get-AccountBadges([string]$id) {
    if ($script:Badges.ContainsKey($id)) { return @($script:Badges[$id]) }
    return @()
}

function Test-TagCloseButton($src) {
    $cur = $src
    while ($cur -and $cur -ne $AccTagsPanel) {
        if ($cur -is [Windows.Controls.Primitives.ButtonBase]) { return $true }
        if ($cur -is [Windows.Media.Visual] -or $cur -is [Windows.Media.Media3D.Visual3D]) {
            $cur = [Windows.Media.VisualTreeHelper]::GetParent($cur)
        } else {
            $cur = [Windows.LogicalTreeHelper]::GetParent($cur)
        }
    }
    return $false
}

function End-TagDrag([bool]$commit) {
    $d = $script:TagDrag
    if (-not $d) { return }
    $script:TagDrag = $null
    if ($AccTagsPanel.IsMouseCaptured) { $AccTagsPanel.ReleaseMouseCapture() }
    $AccTagsPanel.ClearValue([Windows.FrameworkElement]::CursorProperty)
    if ($d.Active) {
        foreach ($c in @($AccTagsPanel.Children)) {
            $c.RenderTransform = $null
            [Windows.Controls.Panel]::SetZIndex($c, 0)
            $c.ClearValue([Windows.UIElement]::OpacityProperty)
        }
        if ($commit -and $d.TargetIndex -ne $d.StartIndex -and $d.TargetIndex -ge 0 -and $d.TargetIndex -lt $script:SettingsTags.Count) {
            $arr = [System.Collections.ArrayList]@($script:SettingsTags)
            $moved = $arr[$d.StartIndex]
            $arr.RemoveAt($d.StartIndex)
            $arr.Insert($d.TargetIndex, $moved)
            $script:SettingsTags = @($arr)
        }
        Render-AccountTags
    }
}

function Move-DraftTag([int]$delta) {
    $tag = $script:SettingsSelectedTag
    if (-not $tag) { return }
    $arr = [System.Collections.ArrayList]@($script:SettingsTags)
    $idx = $arr.IndexOf($tag)
    if ($idx -lt 0) { return }
    $dst = $idx + $delta
    if ($dst -lt 0 -or $dst -ge $arr.Count) { return }
    $arr.RemoveAt($idx)
    $arr.Insert($dst, $tag)
    $script:SettingsTags = @($arr)
    Render-AccountTags
}

function Render-TagEditor {
    $tag = $script:SettingsSelectedTag
    if (-not $tag -or ($script:SettingsTags -notcontains $tag)) {
        $script:SettingsSelectedTag = ''
        $AccTagEditor.Visibility = 'Collapsed'
        return
    }
    $AccTagEditor.Visibility = 'Visible'
    $idx = [Array]::IndexOf(@($script:SettingsTags), $tag)
    $AccTagEditorTitle.Text = "Цвет ярлыка «$tag»"
    $AccTagMoveLeft.IsEnabled = ($idx -gt 0)
    $AccTagMoveRight.IsEnabled = ($idx -ge 0 -and $idx -lt ($script:SettingsTags.Count - 1))

    $curHex = if ($script:SettingsBadgeColors.ContainsKey($tag)) { [string]$script:SettingsBadgeColors[$tag] } else { '' }
    $AccTagColorsPanel.Children.Clear()
    $swatches = @($Palette)
    if ($curHex -and ($swatches -notcontains $curHex)) { $swatches += $curHex }
    foreach ($hex in $swatches) {
        $isSel = ($curHex -and ($curHex -ieq $hex))
        $bdBrush = if ($isSel) { '#FFFFFF' } else { '#292927' }
        $bdThick = if ($isSel) { '2' } else { '1' }
        $chk = if ($isSel) { "<TextBlock Text=`"&#xE73E;`" FontFamily=`"Segoe Fluent Icons, Segoe MDL2 Assets`" FontSize=`"9.5`" FontWeight=`"Bold`" Foreground=`"$(Get-ContrastFg $hex)`" HorizontalAlignment=`"Center`" VerticalAlignment=`"Center`"/>" } else { '' }
        $btn = [Windows.Markup.XamlReader]::Parse(@"
<Button xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Tag="$hex" Width="22" Height="22" Margin="0,0,5,5" Cursor="Hand" ToolTip="$hex" FocusVisualStyle="{x:Null}">
  <Button.Template>
    <ControlTemplate TargetType="Button">
      <Border x:Name="Bd" CornerRadius="6" Background="$hex" BorderBrush="$bdBrush" BorderThickness="$bdThick">$chk</Border>
      <ControlTemplate.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter TargetName="Bd" Property="Opacity" Value="0.88"/>
        </Trigger>
      </ControlTemplate.Triggers>
    </ControlTemplate>
  </Button.Template>
</Button>
"@)
        $btn.Add_Click({
            param($s, $e)
            if ($script:SettingsSelectedTag) {
                $script:SettingsBadgeColors[$script:SettingsSelectedTag] = [string]$s.Tag
                Render-AccountTags
            }
        })
        [void]$AccTagColorsPanel.Children.Add($btn)
    }

    $pickBtn = [Windows.Markup.XamlReader]::Parse(@"
<Button xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Height="22" Margin="0,0,5,5" Cursor="Hand" ToolTip="Выбрать произвольный цвет ярлыка" FocusVisualStyle="{x:Null}">
  <Button.Template>
    <ControlTemplate TargetType="Button">
      <Border x:Name="Bd" CornerRadius="6" Background="#21211F" BorderBrush="#292927" BorderThickness="1" Padding="7,0">
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
          <TextBlock Text="&#xE790;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="10.5" Foreground="#D7D4CD" VerticalAlignment="Center" Margin="0,0,4,0"/>
          <TextBlock Text="Свой…" FontSize="11" Foreground="#D7D4CD" VerticalAlignment="Center"/>
        </StackPanel>
      </Border>
      <ControlTemplate.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter TargetName="Bd" Property="Background" Value="#2A2925"/>
          <Setter TargetName="Bd" Property="BorderBrush" Value="#5AA9FA"/>
        </Trigger>
      </ControlTemplate.Triggers>
    </ControlTemplate>
  </Button.Template>
</Button>
"@)
    $pickBtn.Add_Click({
        if (-not $script:SettingsSelectedTag) { return }
        $cur = if ($script:SettingsBadgeColors.ContainsKey($script:SettingsSelectedTag)) { [string]$script:SettingsBadgeColors[$script:SettingsSelectedTag] } else { '#8E59C5' }
        $picked = Select-ColorDialog $cur
        if ($picked) {
            $script:SettingsBadgeColors[$script:SettingsSelectedTag] = $picked
            Render-AccountTags
        }
    })
    [void]$AccTagColorsPanel.Children.Add($pickBtn)

    $isDef = (-not $curHex)
    $defBg = if ($isDef) { '#252645' } else { '#21211F' }
    $defBr = if ($isDef) { '#8E59C5' } else { '#292927' }
    $defFg = if ($isDef) { '#ACB1F3' } else { '#A2A19C' }
    $defBtn = [Windows.Markup.XamlReader]::Parse(@"
<Button xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Height="22" Margin="0,0,0,5" Cursor="Hand" ToolTip="Стандартный фиолетовый цвет" FocusVisualStyle="{x:Null}">
  <Button.Template>
    <ControlTemplate TargetType="Button">
      <Border x:Name="Bd" CornerRadius="6" Background="$defBg" BorderBrush="$defBr" BorderThickness="1" Padding="7,0">
        <TextBlock Text="Сброс" FontSize="11" Foreground="$defFg" VerticalAlignment="Center"/>
      </Border>
      <ControlTemplate.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter TargetName="Bd" Property="Background" Value="#2A2925"/>
        </Trigger>
      </ControlTemplate.Triggers>
    </ControlTemplate>
  </Button.Template>
</Button>
"@)
    $defBtn.Add_Click({
        if ($script:SettingsSelectedTag) {
            $script:SettingsBadgeColors.Remove($script:SettingsSelectedTag)
            Render-AccountTags
        }
    })
    [void]$AccTagColorsPanel.Children.Add($defBtn)
}

function Render-AccountTags {
    $AccTagsPanel.Children.Clear()
    if ($script:SettingsTags.Count) {
        $AccTagsPanel.Visibility = 'Visible'
        foreach ($tag in $script:SettingsTags) {
            $st = Get-BadgeStyle $tag $script:SettingsBadgeColors
            $isSel = ($script:SettingsSelectedTag -eq $tag)
            $br = if ($isSel) { '#FFFFFF' } else { $st.Border }
            $bt = if ($isSel) { '1.5' } else { '1' }
            $chip = [Windows.Markup.XamlReader]::Parse(@"
<Border xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        CornerRadius="6" Background="$($st.Bg)" BorderBrush="$br" BorderThickness="$bt" Padding="7,3,4,4" Margin="0,0,6,6"
        Cursor="Hand" ToolTip="Нажмите для выбора цвета · потяните для изменения порядка">
  <StackPanel Orientation="Horizontal">
    <TextBlock Text="&#x22EE;" FontSize="11" Foreground="$($st.CloseFg)" Opacity="0.65" VerticalAlignment="Center" Margin="0,0,4,0"/>
    <TextBlock Text="$(Esc $tag)" FontSize="12" FontWeight="SemiBold" Foreground="$($st.Fg)" VerticalAlignment="Center"/>
    <Button Tag="$(Esc $tag)" Content="&#xD7;" Background="Transparent" BorderThickness="0" Foreground="$($st.CloseFg)"
            FontSize="13" FontWeight="SemiBold" Padding="6,0,4,1" Margin="2,0,0,0" Cursor="Hand" VerticalAlignment="Center" ToolTip="Удалить ярлык"/>
  </StackPanel>
</Border>
"@)
            $chip.Tag = $tag
            $rm = $chip.Child.Children[2]
            $rm.Add_Click({ param($s, $e) $e.Handled = $true; Remove-DraftTag ([string]$s.Tag) })
            $chip.Add_PreviewMouseLeftButtonDown({
                param($s, $e)
                if (Test-TagCloseButton $e.OriginalSource) { return }
                $script:TagDrag = @{
                    Active   = $false
                    Chip     = $s
                    Tag      = [string]$s.Tag
                    StartPos = $e.GetPosition($AccTagsPanel)
                }
            })
            [void]$AccTagsPanel.Children.Add($chip)
        }
    } else {
        $AccTagsPanel.Visibility = 'Collapsed'
    }
    Render-TagEditor

    $AccQuickTags.Children.Clear()
    $allKnown = @()
    foreach ($k in $script:Badges.Keys) {
        foreach ($t in @($script:Badges[$k])) {
            $s = ([string]$t).Trim()
            if ($s -and ($allKnown -notcontains $s) -and ($script:SettingsTags -notcontains $s)) { $allKnown += $s }
        }
    }
    if ($allKnown.Count) {
        $AccQuickTags.Visibility = 'Visible'
        foreach ($tag in $allKnown) {
            $qst = Get-BadgeStyle $tag $script:SettingsBadgeColors
            $dotXaml = if ($qst.Hex) { "<Ellipse Width=`"6`" Height=`"6`" Fill=`"$($qst.Dot)`" VerticalAlignment=`"Center`" Margin=`"0,1,5,0`"/>" } else { '' }
            $qb = [Windows.Markup.XamlReader]::Parse(@"
<Button xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Tag="$(Esc $tag)" Cursor="Hand" Margin="0,0,6,6" ToolTip="Добавить ярлык">
  <Button.Template>
    <ControlTemplate TargetType="Button">
      <Border x:Name="Bd" CornerRadius="6" Background="#181816" BorderBrush="#292927" BorderThickness="1" Padding="8,3,8,4">
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
          $dotXaml
          <TextBlock Text="+ $(Esc $tag)" FontSize="11.5" Foreground="#A2A19C"/>
        </StackPanel>
      </Border>
      <ControlTemplate.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter TargetName="Bd" Property="Background" Value="#2A2925"/>
          <Setter TargetName="Bd" Property="BorderBrush" Value="$($qst.Dot)"/>
        </Trigger>
      </ControlTemplate.Triggers>
    </ControlTemplate>
  </Button.Template>
</Button>
"@)
            $qb.Add_Click({ param($s, $e) Add-DraftTag ([string]$s.Tag) })
            [void]$AccQuickTags.Children.Add($qb)
        }
    } else {
        $AccQuickTags.Visibility = 'Collapsed'
    }
}

function Add-DraftTag([string]$text) {
    $t = $text.Trim()
    if ($t -and ($script:SettingsTags -notcontains $t)) {
        $script:SettingsTags = @($script:SettingsTags) + @($t)
        Render-AccountTags
    }
    $AccBadgeInput.Text = ''
    [void]$AccBadgeInput.Focus()
}

function Remove-DraftTag([string]$tag) {
    $script:SettingsTags = @($script:SettingsTags | Where-Object { $_ -ne $tag })
    if ($script:SettingsSelectedTag -eq $tag) { $script:SettingsSelectedTag = '' }
    Render-AccountTags
}

function Render-AccountColors {
    $activeColor = if ($script:SettingsColor) { $script:SettingsColor } else { $script:SettingsDefaultColor }
    $AccAvatarPreview.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($activeColor))
    $AccAvatarInitial.Text = $script:SettingsInitial
    $AccAvatarInitial.Foreground = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString((Get-ContrastFg $activeColor)))

    $AccColorsPanel.Children.Clear()
    $swatches = @($Palette)
    if ($script:SettingsColor -and ($swatches -notcontains $script:SettingsColor)) {
        $swatches += $script:SettingsColor
    }
    foreach ($hex in $swatches) {
        $isSel = ($activeColor -ieq $hex)
        $bdBrush = if ($isSel) { '#FFFFFF' } else { '#292927' }
        $bdThick = if ($isSel) { '2' } else { '1' }
        $chk = if ($isSel) { "<TextBlock Text=`"&#xE73E;`" FontFamily=`"Segoe Fluent Icons, Segoe MDL2 Assets`" FontSize=`"10`" FontWeight=`"Bold`" Foreground=`"$(Get-ContrastFg $hex)`" HorizontalAlignment=`"Center`" VerticalAlignment=`"Center`"/>" } else { '' }
        $btn = [Windows.Markup.XamlReader]::Parse(@"
<Button xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Tag="$hex" Width="24" Height="24" Margin="0,0,6,6" Cursor="Hand" ToolTip="$hex" FocusVisualStyle="{x:Null}">
  <Button.Template>
    <ControlTemplate TargetType="Button">
      <Border x:Name="Bd" CornerRadius="7" Background="$hex" BorderBrush="$bdBrush" BorderThickness="$bdThick">$chk</Border>
      <ControlTemplate.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter TargetName="Bd" Property="Opacity" Value="0.88"/>
        </Trigger>
      </ControlTemplate.Triggers>
    </ControlTemplate>
  </Button.Template>
</Button>
"@)
        $btn.Add_Click({
            param($s, $e)
            $script:SettingsColor = [string]$s.Tag
            Render-AccountColors
        })
        [void]$AccColorsPanel.Children.Add($btn)
    }

    $pickBtn = [Windows.Markup.XamlReader]::Parse(@"
<Button xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Height="24" Margin="0,0,6,6" Cursor="Hand" ToolTip="Выбрать произвольный цвет" FocusVisualStyle="{x:Null}">
  <Button.Template>
    <ControlTemplate TargetType="Button">
      <Border x:Name="Bd" CornerRadius="7" Background="#21211F" BorderBrush="#292927" BorderThickness="1" Padding="8,0">
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
          <TextBlock Text="&#xE790;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="11" Foreground="#D7D4CD" VerticalAlignment="Center" Margin="0,0,5,0"/>
          <TextBlock Text="Свой…" FontSize="11.5" Foreground="#D7D4CD" VerticalAlignment="Center"/>
        </StackPanel>
      </Border>
      <ControlTemplate.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter TargetName="Bd" Property="Background" Value="#2A2925"/>
          <Setter TargetName="Bd" Property="BorderBrush" Value="#5AA9FA"/>
        </Trigger>
      </ControlTemplate.Triggers>
    </ControlTemplate>
  </Button.Template>
</Button>
"@)
    $pickBtn.Add_Click({
        $cur = if ($script:SettingsColor) { $script:SettingsColor } else { $script:SettingsDefaultColor }
        $picked = Select-ColorDialog $cur
        if ($picked) {
            $script:SettingsColor = $picked
            Render-AccountColors
        }
    })
    [void]$AccColorsPanel.Children.Add($pickBtn)

    $isAuto = (-not $script:SettingsColor)
    $autoBg = if ($isAuto) { $script:Theme.Tint } else { '#21211F' }
    $autoBr = if ($isAuto) { $script:Theme.Accent } else { '#292927' }
    $autoFg = if ($isAuto) { '#FFFFFF' } else { '#A2A19C' }
    $autoBtn = [Windows.Markup.XamlReader]::Parse(@"
<Button xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Height="24" Margin="0,0,0,6" Cursor="Hand" ToolTip="Сбросить на автоматический цвет по имени" FocusVisualStyle="{x:Null}">
  <Button.Template>
    <ControlTemplate TargetType="Button">
      <Border x:Name="Bd" CornerRadius="7" Background="$autoBg" BorderBrush="$autoBr" BorderThickness="1" Padding="8,0">
        <TextBlock Text="Авто" FontSize="11.5" Foreground="$autoFg" VerticalAlignment="Center"/>
      </Border>
      <ControlTemplate.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter TargetName="Bd" Property="Background" Value="#2A2925"/>
        </Trigger>
      </ControlTemplate.Triggers>
    </ControlTemplate>
  </Button.Template>
</Button>
"@)
    $autoBtn.Add_Click({
        $script:SettingsColor = ''
        Render-AccountColors
    })
    [void]$AccColorsPanel.Children.Add($autoBtn)
}

function Show-AccountSettings([string]$id, [string]$selectTag = '') {
    $script:SettingsTarget = $id
    $title = Get-AccountTitle $id
    $AccTitle.Text = "Настройки · $title"
    $script:SettingsDefaultColor = Get-ColorFor $title
    $script:SettingsInitial = if ($title) { $title.Substring(0, 1).ToUpper() } else { '?' }
    $script:SettingsColor = if ($script:Colors.ContainsKey($id)) { [string]$script:Colors[$id] } else { '' }
    Render-AccountColors

    $script:SettingsTags = @(Get-AccountBadges $id)
    $script:SettingsBadgeColors = @{}
    foreach ($k in $script:BadgeColors.Keys) { $script:SettingsBadgeColors[$k] = [string]$script:BadgeColors[$k] }
    $script:SettingsSelectedTag = if ($selectTag -and ($script:SettingsTags -contains $selectTag)) { $selectTag } else { '' }
    $script:TagDrag = $null
    $AccBadgeInput.Text = ''
    Render-AccountTags
    $AccQuotasSection.Visibility = 'Visible'
    $prefs = Get-QuotaPrefs $id
    if ($id -like 'codex:*') {
        $AccQuotasGemini.Visibility = 'Collapsed'
        $AccQuotasCodex.Visibility = 'Visible'
        $QOptC5h.IsChecked = ($prefs -contains 'codex-5h')
        $QOptCWeek.IsChecked = ($prefs -contains 'codex-weekly')
    } else {
        $AccQuotasGemini.Visibility = 'Visible'
        $AccQuotasCodex.Visibility = 'Collapsed'
        $QOptG5h.IsChecked = ($prefs -contains 'gemini-5h')
        $QOptGWeek.IsChecked = ($prefs -contains 'gemini-weekly')
        $QOptO5h.IsChecked = ($prefs -contains '3p-5h')
        $QOptOWeek.IsChecked = ($prefs -contains '3p-weekly')
    }
    $AccountOverlay.Visibility = 'Visible'
    [void]$AccBadgeInput.Focus()
}

function Save-AccountSettings {
    $id = $script:SettingsTarget
    if (-not $id) { $AccountOverlay.Visibility = 'Collapsed'; return }
    if ($script:TagDrag) { End-TagDrag $false }
    $pendingTag = $AccBadgeInput.Text.Trim()
    if ($pendingTag -and ($script:SettingsTags -notcontains $pendingTag)) {
        $script:SettingsTags = @($script:SettingsTags) + @($pendingTag)
    }
    $AccountOverlay.Visibility = 'Collapsed'
    if ($script:SettingsTags.Count) { $script:Badges[$id] = [object[]]$script:SettingsTags }
    else { $script:Badges.Remove($id) }

    $script:BadgeColors = @{}
    foreach ($k in $script:SettingsBadgeColors.Keys) {
        $hex = ([string]$script:SettingsBadgeColors[$k]).Trim()
        if ($k -and $hex -match '^#[0-9A-Fa-f]{6}$') { $script:BadgeColors[$k] = $hex.ToUpperInvariant() }
    }

    if ($script:SettingsColor -and $script:SettingsColor -match '^#[0-9A-Fa-f]{6}$') {
        $script:Colors[$id] = $script:SettingsColor.ToUpperInvariant()
    } else {
        $script:Colors.Remove($id)
    }

    if ($id -like 'codex:*') {
        $prefs = @()
        if ($QOptC5h.IsChecked) { $prefs += 'codex-5h' }
        if ($QOptCWeek.IsChecked) { $prefs += 'codex-weekly' }
        $script:QuotaPrefs[$id] = [object[]]$prefs
    } else {
        $prefs = @()
        if ($QOptG5h.IsChecked) { $prefs += 'gemini-5h' }
        if ($QOptGWeek.IsChecked) { $prefs += 'gemini-weekly' }
        if ($QOptO5h.IsChecked) { $prefs += '3p-5h' }
        if ($QOptOWeek.IsChecked) { $prefs += '3p-weekly' }
        $script:QuotaPrefs[$id] = [object[]]$prefs
    }

    $script:SettingsTarget = $null
    $script:SettingsTags = @()
    $script:SettingsBadgeColors = @{}
    $script:SettingsSelectedTag = ''
    $script:SettingsColor = ''
    Save-Cache
    $script:LastSig = ''
    Render
}

function Test-DragInteractive($src) {
    $cur = $src
    while ($cur -and $cur -ne $List) {
        if ($cur -is [Windows.Controls.Primitives.ButtonBase]) { return $true }
        if ($cur -is [Windows.FrameworkElement] -and ($cur.Name -eq 'Plan' -or $cur.Name -eq 'CustomTag')) { return $true }
        if ($cur -is [Windows.Media.Visual] -or $cur -is [Windows.Media.Media3D.Visual3D]) {
            $cur = [Windows.Media.VisualTreeHelper]::GetParent($cur)
        } else {
            $cur = [Windows.LogicalTreeHelper]::GetParent($cur)
        }
    }
    return $false
}

function End-Drag([bool]$commit) {
    $d = $script:Drag
    if (-not $d) { return }
    $script:Drag = $null
    if ($List.IsMouseCaptured) { $List.ReleaseMouseCapture() }
    $List.ClearValue([Windows.FrameworkElement]::CursorProperty)
    if ($d.Active) {
        foreach ($c in @($List.Children)) {
            $c.RenderTransform = $null
            [Windows.Controls.Panel]::SetZIndex($c, 0)
            $c.ClearValue([Windows.UIElement]::OpacityProperty)
            $c.ClearValue([Windows.Controls.Border]::BorderBrushProperty)
            $c.ClearValue([Windows.Controls.Border]::BackgroundProperty)
        }
        if ($commit -and $d.TargetIndex -ne $d.StartIndex -and $d.TargetIndex -ge 0) {
            $ids = [System.Collections.ArrayList]@($List.Children | ForEach-Object { [string]$_.Tag })
            $moved = $ids[$d.StartIndex]
            $ids.RemoveAt($d.StartIndex)
            $ids.Insert($d.TargetIndex, $moved)
            if ($script:Provider -eq 'codex') { $script:CodexOrder = @($ids) } else { $script:Order = @($ids) }
            Save-Cache
            $script:LastSig = ''
        }
        Render
    }
}

function Resolve-OrderedIds([string[]]$savedOrder, [string[]]$defaultIds) {
    $avail = @{}
    foreach ($id in @($defaultIds)) { if ($id) { $avail[$id] = $true } }
    $res = @()
    $seen = @{}
    foreach ($id in @($savedOrder)) {
        if ($id -and $avail.ContainsKey($id) -and -not $seen.ContainsKey($id)) {
            $res += $id
            $seen[$id] = $true
        }
    }
    foreach ($id in @($defaultIds)) {
        if ($id -and -not $seen.ContainsKey($id)) {
            $res += $id
            $seen[$id] = $true
        }
    }
    return $res
}

function Render {
    if (($script:Drag -and $script:Drag.Active) -or ($script:ActiveMenu -and $script:ActiveMenu.IsOpen)) { return }

    $byId = @{}
    $defaultIds = @()
    if ($script:Provider -eq 'codex') {
        foreach ($ce in @($script:CodexRuntime)) {
            $parts = @()
            if ($ce.Desc) { $parts += $ce.Desc }
            if ($ce.Email -and $ce.Email -ne $ce.Desc -and $ce.Email -ne $ce.Title) { $parts += $ce.Email }
            $sub = $parts -join ' · '
            $warn = $false
            if ($ce.Missing -and -not $ce.IsMain) {
                $sub = if ($sub) { "$sub · папка не найдена" } else { 'Папка CODEX_HOME не найдена' }
                $warn = $true
            } elseif (-not $ce.HasAuth) {
                $sub = if ($sub) { "$sub · нужен вход" } elseif ($ce.IsMain) { 'Основной профиль (~/.codex)' } else { 'Нужно войти в Codex' }
                if (-not $ce.IsMain) { $warn = $true }
            } elseif (-not $sub) {
                $sub = if ($ce.Linked) { 'Подключено без перелогина' } elseif ($ce.IsMain) { 'Основной профиль Codex' } else { 'Вход выполнен' }
            }
            $extraBadges = @(Get-AccountBadges $ce.Id)
            $cInf = $script:Info[$ce.Id]
            $cState = Get-State $ce.Id
            $cLive = ($cState -eq 'running') -or $script:CodexQuotaLive.ContainsKey($ce.Id)
            $cPlan = if ($ce.Plan) { [string]$ce.Plan } elseif ($cInf -and $cInf.Plan) { [string]$cInf.Plan } else { '' }
            $byId[$ce.Id] = [pscustomobject]@{
                Id = $ce.Id; Title = $ce.Title; Sub = $sub; Warn = $warn
                Color = (Get-AccountColor $ce.Id $ce.Title); Initial = $ce.Title.Substring(0, 1).ToUpper()
                State = $cState; IsMain = $ce.IsMain; IsCodex = $true; Linked = $ce.Linked
                Plan = $cPlan
                Badges = $extraBadges
                Quotas = $(if ($ce.HasAuth) { @(Get-QuotaRows $ce.Id $cInf $cLive) } else { @() })
                Tip = "CODEX_HOME: $($ce.CodexHome)"
            }
            $defaultIds += $ce.Id
        }
        $curOrder = @($script:CodexOrder)
    } else {
        $mainInfo = $script:Info['__main__']
        $mainEmail = if ($mainInfo -and $mainInfo.Email) { [string]$mainInfo.Email } else { '' }
        $mainName = if ($mainInfo -and $mainInfo.Name) { [string]$mainInfo.Name } else { '' }
        $mainTitle = if ($mainName) { $mainName } elseif ($mainEmail) { $mainEmail } else { 'Основной' }
        $mainSub = if ($mainEmail -and $mainEmail -ne $mainTitle) { $mainEmail } else { 'Обычный запуск Antigravity' }
        $byId['__main__'] = [pscustomobject]@{
            Id = '__main__'; Title = $mainTitle; Sub = $mainSub; Warn = $false
            Color = (Get-AccountColor '__main__' $mainTitle); Initial = $mainTitle.Substring(0, 1).ToUpper()
            State = (Get-State '__main__'); IsMain = $true; IsCodex = $false; Linked = $false
            Plan = $(if ($mainInfo) { [string]$mainInfo.Plan } else { '' })
            Badges = @(Get-AccountBadges '__main__')
            Quotas = @(Get-QuotaRows '__main__' $mainInfo $script:LsByKey.ContainsKey('__main__'))
            Tip = ''
        }
        foreach ($p in $script:Profiles) {
            $inf = $script:Info[$p.Name]
            $email = $p.Email
            if (-not $email -and $inf) { $email = [string]$inf.Email }
            $parts = @()
            if ($p.Desc) { $parts += $p.Desc }
            if ($email -and $email -ne $p.Desc) { $parts += $email }
            $sub = $parts -join ' · '
            $warn = $false
            if (-not $p.HasToken) { $sub = if ($sub) { "$sub · нужно войти" } else { 'Нужно войти в Google-аккаунт' }; $warn = $true }
            elseif (-not $sub) { $sub = 'Вход выполнен' }
            $byId[$p.Name] = [pscustomobject]@{
                Id = $p.Name; Title = $p.Name; Sub = $sub; Warn = $warn
                Color = (Get-AccountColor $p.Name $p.Name); Initial = $p.Name.Substring(0, 1).ToUpper()
                State = (Get-State $p.Name); IsMain = $false; IsCodex = $false; Linked = $false
                Plan = $(if ($inf -and $p.HasToken) { [string]$inf.Plan } else { '' })
                Badges = @(Get-AccountBadges $p.Name)
                Quotas = $(if ($p.HasToken) { @(Get-QuotaRows $p.Name $inf $script:LsByKey.ContainsKey($p.Name)) } else { @() })
                Tip = ''
            }
        }
        $defaultIds = @('__main__') + @($script:Profiles | ForEach-Object { $_.Name })
        $curOrder = @($script:Order)
    }

    $orderedIds = @(Resolve-OrderedIds $curOrder $defaultIds)
    $items = @($orderedIds | ForEach-Object { $byId[$_] })

    $sig = "$($script:Provider)||" + (($items | ForEach-Object {
        $bSig = (@($_.Badges) | ForEach-Object { $bc = if ($script:BadgeColors.ContainsKey($_)) { $script:BadgeColors[$_] } else { '' }; "$_=$bc" }) -join ','
        "$($_.Id)|$($_.Title)|$($_.Sub)|$($_.Color)|$($_.Initial)|$($_.State)|$($_.Warn)|$($_.Plan)|$($_.Linked)|$bSig|" + (($_.Quotas | ForEach-Object { "$($_.Id)/$($_.Label)/$($_.Text)/$($_.Live)" }) -join ',')
    }) -join ';')
    if ($sig -eq $script:LastSig) { return }
    $script:LastSig = $sig

    $List.Children.Clear()
    foreach ($it in $items) { [void]$List.Children.Add((New-Card $it)) }

    $total = $items.Count
    $up = @($items | Where-Object { $_.State -eq 'running' }).Count
    if ($script:Provider -eq 'codex') {
        $pref = if ($ProviderBar -and $ProviderBar.Visibility -eq 'Collapsed') { 'Codex · ' } else { '' }
        $Subtitle.Text = "$pref$total $(Get-Plural $total 'окружение' 'окружения' 'окружений') · $up запущено"
    } else {
        $Subtitle.Text = "$total $(Get-Plural $total 'аккаунт' 'аккаунта' 'аккаунтов') · $up $(Get-Plural $up 'запущен' 'запущено' 'запущено')"
    }
    $BtnStopAll.IsEnabled = $up -gt 0
}

function New-Card($it) {
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $quotaXaml = ''
    $ci = [Globalization.CultureInfo]::InvariantCulture
    $qBlocks = [System.Collections.ArrayList]::new()
    $curGrp = ''
    $curRows = ''
    foreach ($q in @($it.Quotas | Where-Object { $_ })) {
        $qid = [string]$q.Id
        $grp = if ($qid -like 'gemini-*') { 'g' } elseif ($qid -like '3p-*') { 'c' } else { 'o' }
        if ($curGrp -and $grp -ne $curGrp) {
            [void]$qBlocks.Add([pscustomobject]@{ Grp = $curGrp; Rows = $curRows })
            $curRows = ''
        }
        $curGrp = $grp
        $frac = [math]::Max([math]::Min([double]$q.Frac, 1.0), 0.0)
        $parts = ([string]$q.Text) -split ' · ', 2
        $leftText = if ($parts.Count -gt 1) { $parts[1] } else { '' }
        $resetSpan = if ($leftText -eq 'сброшен') { ' · сброшен' } elseif ($leftText) { " · $leftText" } else { '' }
        $qLabel = if ($qid -like '*weekly*') { 'Недельный' } elseif ($qid -like '*5h*') { '5-часовой' } else { [string]$q.Label }
        $f = [math]::Max($frac, 0.02)
        if ($f -ge 0.995) { $arc = 'M8,1.1 A6.9,6.9 0 1 1 7.99,1.1' }
        else {
            $ang = $f * 2 * [math]::PI
            $lg = if ($f -gt 0.5) { 1 } else { 0 }
            $arc = 'M8,1.1 A6.9,6.9 0 {0} 1 {1},{2}' -f $lg, (8 + 6.9 * [math]::Sin($ang)).ToString('0.###', $ci), (8 - 6.9 * [math]::Cos($ang)).ToString('0.###', $ci)
        }
        $low = ($frac -lt 0.25)
        $curRows += $QuotaRowXaml.Replace('__LABEL__', (Esc $qLabel)).Replace('__RESET__', (Esc $resetSpan)).
            Replace('__PCT__', (Esc ($parts[0] + ' осталось'))).Replace('__FW__', $(if ($low) { 'SemiBold' } else { 'Normal' })).Replace('__PCTFG__', $(if ($low) { [string]$q.Color } else { '#A2A19C' })).
            Replace('__TIP__', ((Esc $q.Tip) -replace "`n", '&#10;')).Replace('__COLOR__', [string]$q.Color).Replace('__OP__', $(if ($q.Live) { '1' } else { '0.6' })).Replace('__ARC__', $arc)
    }
    if ($curRows) { [void]$qBlocks.Add([pscustomobject]@{ Grp = $curGrp; Rows = $curRows }) }
    for ($bi = 0; $bi -lt $qBlocks.Count; $bi++) {
        $blk = $qBlocks[$bi]
        $ic = if ($blk.Grp -eq 'g') { $IconGeminiXaml } elseif ($blk.Grp -eq 'c') { $IconClaudeXaml } else { '' }
        $sep = if ($bi -gt 0) { ' BorderBrush="#292927" BorderThickness="0,1,0,0" Margin="0,4,0,0" Padding="0,4,0,0"' } else { '' }
        $quotaXaml += "<Border$sep><Grid><Grid.ColumnDefinitions><ColumnDefinition Width=`"40`"/><ColumnDefinition Width=`"*`"/></Grid.ColumnDefinitions>$ic<StackPanel Grid.Column=`"1`" Margin=`"12,0,0,0`">$($blk.Rows)</StackPanel></Grid></Border>"
    }
    $x = $CardXaml.Replace('__COLOR__', $it.Color).Replace('__FG__', (Get-ContrastFg $it.Color)).Replace('__INITIAL__', (Esc $it.Initial)).Replace('__TITLE__', (Esc $it.Title)).
        Replace('__SUB__', (Esc $it.Sub)).Replace('__QUOTAS__', $quotaXaml)
    $card = [Windows.Markup.XamlReader]::Parse($x)
    $card.Tag = $it.Id

    $mainBd = $card.FindName('MainBadge')
    $planBd = $card.FindName('Plan')
    $titleRow = $card.FindName('TitleRow')
    if ($it.IsMain) { $mainBd.Visibility = 'Visible' }
    if ($it.PSObject.Properties['Linked'] -and $it.Linked) {
        $lb = [Windows.Markup.XamlReader]::Parse(@"
<Border xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        CornerRadius="5" Background="#11372A" BorderBrush="#0CA370" BorderThickness="1" Padding="5,1,5,1.5" Margin="0,1,4,2" VerticalAlignment="Center" ToolTip="$(Esc $it.Tip)">
  <TextBlock Text="Подключено" FontSize="10" FontWeight="SemiBold" Foreground="#19C58D"/>
</Border>
"@)
        [void]$titleRow.Children.Add($lb)
    }
    if ($it.Plan) {
        $card.FindName('PlanText').Text = $it.Plan
        $planBd.Visibility = 'Visible'
    }
    if ($it.PSObject.Properties['Tip'] -and $it.Tip) { $card.ToolTip = $it.Tip }
    $planBd.Tag = $it.Id
    $planBd.Add_MouseLeftButtonUp({ param($s, $e) $e.Handled = $true; Show-AccountSettings ([string]$s.Tag) })
    foreach ($tag in @($it.Badges)) {
        if (-not $tag) { continue }
        $st = Get-BadgeStyle $tag
        $tb = [Windows.Markup.XamlReader]::Parse(@"
<Border xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        Name="CustomTag" CornerRadius="5" Background="$($st.Bg)" BorderBrush="$($st.Border)" BorderThickness="1" Padding="5,1,5,1.5" Margin="0,1,4,2" VerticalAlignment="Center" Cursor="Hand" ToolTip="Нажмите, чтобы настроить цвет и порядок ярлыков">
  <TextBlock Text="$(Esc $tag)" FontSize="10" FontWeight="SemiBold" Foreground="$($st.Fg)"/>
</Border>
"@)
        $tb.Tag = @{ Id = $it.Id; Tag = $tag }
        $tb.Add_MouseLeftButtonUp({
            param($s, $e)
            $e.Handled = $true
            Show-AccountSettings ([string]$s.Tag.Id) ([string]$s.Tag.Tag)
        })
        [void]$titleRow.Children.Add($tb)
    }

    if (-not $quotaXaml) { $card.FindName('Quotas').Visibility = 'Collapsed' }

    if ($it.Warn) { $card.FindName('Sub').Foreground = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#EABA34')) }

    $dot = $card.FindName('Dot')
    $dotColor = switch ($it.State) { 'running' { '#19C58D' } 'starting' { '#EABA34' } 'stopping' { '#EABA34' } default { '#5A5955' } }
    $dot.Fill = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($dotColor))

    $btn = $card.FindName('Primary')
    $btn.Tag = $it.Id
    switch ($it.State) {
        'running'  { $btn.Content = 'Открыть';     $btn.Style = $Window.FindResource('SoftBtn') }
        'starting' { $btn.Content = 'Запуск…';     $btn.Style = $Window.FindResource('SoftBtn'); $btn.IsEnabled = $false }
        'stopping' { $btn.Content = 'Остановка…';  $btn.Style = $Window.FindResource('SoftBtn'); $btn.IsEnabled = $false }
        default    { $btn.Content = 'Запустить';   $btn.Style = $Window.FindResource('PrimaryBtn') }
    }
    $btn.Add_Click({ param($s, $e) Invoke-Primary ([string]$s.Tag) })

    $more = $card.FindName('More')
    $more.Style = $Window.FindResource('IconBtn')
    $more.Tag = $it.Id
    $more.Add_Click({ param($s, $e) Show-ProfileMenu $s })

    $brw = $card.FindName('Browser')
    $brw.Style = $Window.FindResource('IconBtn')
    $brw.Tag = $it.Id
    $brw.Add_Click({ param($s, $e) Invoke-Browser ([string]$s.Tag) })
    if ($it.IsMain -or ($it.PSObject.Properties['IsCodex'] -and $it.IsCodex)) { $brw.Visibility = 'Collapsed' }

    $card.Add_PreviewMouseLeftButtonDown({
        param($s, $e)
        if (Test-DragInteractive $e.OriginalSource) { return }
        if ($e.ClickCount -eq 2) {
            $script:Drag = $null
            Invoke-Primary ([string]$s.Tag)
            $e.Handled = $true
            return
        }
        $script:Drag = @{
            Active = $false
            Card   = $s
            StartY = $e.GetPosition($List).Y
        }
    })
    return $card
}

# --- действия -----------------------------------------------------------------------
# Фоновая команда через cmd без окна; вывод собирается в файл и разбирается в Complete-Job
function Start-BgCommand([string]$Kind, [string]$Name, [string]$CommandLine, $Extra) {
    $out = Join-Path $script:TempDir ([guid]::NewGuid().ToString('N') + '.log')
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $env:ComSpec
    $psi.Arguments = '/d /s /c "' + $CommandLine + ' > "' + $out + '" 2>&1"'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.EnvironmentVariables['PYTHONIOENCODING'] = 'utf-8'
    try { $proc = [System.Diagnostics.Process]::Start($psi) }
    catch { Show-Toast "Не удалось выполнить команду: $($_.Exception.Message)" -IsError; return $false }
    [void]$script:Jobs.Add([pscustomobject]@{ Proc = $proc; Out = $out; Kind = $Kind; Name = $Name; Extra = $Extra })
    return $true
}

function Invoke-Pgrav([string]$Kind, [string]$Name, [string[]]$PgArgs, $Extra) {
    if (-not (Test-Path $script:Pgrav)) { Show-Toast 'pgrav не найден. Установите ParaGravity или проверьте PATH.' -IsError; return $false }
    $argStr = ($PgArgs | ForEach-Object {
        $a = ([string]$_) -replace '["%]', ''
        if ($a -match '\s' -or $a -eq '') { '"' + $a + '"' } else { $a }
    }) -join ' '
    return (Start-BgCommand $Kind $Name ('"' + $script:Pgrav + '" ' + $argStr) $Extra)
}

function Complete-Job($j) {
    $code = $j.Proc.ExitCode
    $text = ''
    try { $text = Read-TextUtf8 $j.Out } catch {}
    Remove-Item $j.Out -Force -ErrorAction SilentlyContinue
    $text = $text -replace "$([char]27)\[[0-9;]*m", ''
    $lines = @($text -split "`r?`n" | Where-Object { $_.Trim() })
    $last = if ($lines.Count) { $lines[-1].Trim() } else { '' }
    $errLine = ($lines | Where-Object { $_ -match 'Error' } | Select-Object -Last 1)
    if (-not $errLine) { $errLine = $last }

    switch ($j.Kind) {
        'launch' {
            if ($code -ne 0) { $script:Pending.Remove($j.Name); Show-Toast "Не удалось запустить «$($j.Name)»: $errLine" -IsError }
            Start-StatusQuery
        }
        'stop' {
            if ($code -ne 0) { $script:Pending.Remove($j.Name); Show-Toast "Не удалось остановить «$($j.Name)»: $errLine" -IsError }
            Start-StatusQuery
        }
        'create' {
            $NewOk.IsEnabled = $true; $NewOk.Content = 'Создать'
            if ($code -ne 0) {
                if ($j.Extra) { $script:Pending.Remove($j.Name) }
                $NewError.Text = if ($errLine) { $errLine } else { "pgrav завершился с кодом $code" }
                $NewError.Visibility = 'Visible'
            } else {
                $CreateOverlay.Visibility = 'Collapsed'
                if ($j.Extra) { Show-Toast "Профиль «$($j.Name)» создан. Войдите в Google в открывшемся окне." }
                else { Show-Toast "Профиль «$($j.Name)» создан." }
            }
            Start-StatusQuery
        }
        'delete' {
            if ($code -ne 0) { Show-Toast "Не удалось удалить «$($j.Name)»: $errLine" -IsError }
            else {
                $script:Order = @($script:Order | Where-Object { $_ -ne $j.Name })
                $script:Badges.Remove($j.Name)
                $script:Colors.Remove($j.Name)
                $script:QuotaPrefs.Remove($j.Name)
                Load-Profiles
                Save-Cache
                Show-Toast "Профиль «$($j.Name)» удалён."
            }
            Start-StatusQuery
        }
        'doctor' {
            $BtnDoctor.IsEnabled = $true
            if ($code -ne 0) { Show-Toast "Проверка завершилась с ошибкой: $errLine" -IsError }
            else { Show-Toast "Проверка профилей: $last" }
            Start-StatusQuery
        }
        'stopmain' {
            if ($code -ne 0) { $script:Pending.Remove('__main__'); Show-Toast "Не удалось закрыть основной аккаунт: $last" -IsError }
            Start-StatusQuery
        }
        'stopcodex' {
            if ($code -ne 0 -and $code -ne 128) { $script:Pending.Remove($j.Name); Show-Toast "Не удалось закрыть Codex: $last" -IsError }
            Start-StatusQuery
        }
        'stats' {
            if ($j.Name -eq $script:StatsKey) { $script:StatsLoading = $false }
            $start = $text.IndexOf('{')
            try {
                if ($code -ne 0 -or $start -lt 0) { throw ($(if ($last) { $last } else { "код $code" })) }
                $data = $text.Substring($start) | ConvertFrom-Json
                $data | Add-Member -NotePropertyName At -NotePropertyValue (Get-Date) -Force
                $script:StatsData[$j.Name] = $data
                $script:StatsError = ''
            } catch {
                $script:StatsError = "Не удалось посчитать статистику: $($_.Exception.Message)"
            }
            if ($j.Name -eq $script:StatsKey) { Render-Stats }
        }
    }
}

function Initialize-WinApi {
    if ('Agy.Win' -as [type]) { return }
    Add-Type -Namespace 'Agy' -Name 'Win' -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
[DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr h, int cmd);
[DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
public delegate bool EnumProc(IntPtr h, IntPtr l);
[DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr l);
[DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
[DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
[DllImport("user32.dll")] static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
// Посылает WM_CLOSE всем видимым окнам процесса — как нажатие на крестик
public static int CloseWindows(int pid) {
    int n = 0;
    EnumWindows((h, l) => {
        uint p; GetWindowThreadProcessId(h, out p);
        if (p == (uint)pid && IsWindowVisible(h)) { PostMessage(h, 0x0010, IntPtr.Zero, IntPtr.Zero); n++; }
        return true;
    }, IntPtr.Zero);
    return n;
}
'@
}

function Close-Pids([int[]]$pids) {
    Initialize-WinApi
    $n = 0
    foreach ($procId in $pids) { if ($procId) { $n += [Agy.Win]::CloseWindows($procId) } }
    return $n
}

function Focus-Pids([int[]]$pids) {
    Initialize-WinApi
    foreach ($procId in $pids) {
        $proc = Get-Process -Id $procId -ErrorAction SilentlyContinue
        if ($proc -and $proc.MainWindowHandle -ne [IntPtr]::Zero) {
            $h = $proc.MainWindowHandle
            if ([Agy.Win]::IsIconic($h)) { [void][Agy.Win]::ShowWindowAsync($h, 9) }
            [void][Agy.Win]::SetForegroundWindow($h)
            return $true
        }
    }
    return $false
}

function Invoke-CodexLaunch([string]$id) {
    $ce = $script:CodexRuntime | Where-Object { $_.Id -eq $id } | Select-Object -First 1
    if (-not $ce) { Show-Toast 'Окружение Codex не найдено.' -IsError; return $false }

    $app = Resolve-CodexApp
    if (-not $app) {
        Show-Toast 'Codex Desktop не найден. Укажите путь к Codex.exe кнопкой настроек внизу.' -IsError
        Show-CodexAppSettings
        return $false
    }

    if ($ce.IsMain) {
        try {
            if ($app.Mode -eq 'msix') {
                $launched = $false
                if ($app.AliasExe -and (Test-Path $app.AliasExe)) {
                    try {
                        $psi = New-Object System.Diagnostics.ProcessStartInfo
                        $psi.FileName = $app.AliasExe
                        $psi.UseShellExecute = $false
                        if ($psi.EnvironmentVariables.ContainsKey('CODEX_ELECTRON_USER_DATA_PATH')) {
                            $psi.EnvironmentVariables.Remove('CODEX_ELECTRON_USER_DATA_PATH')
                        }
                        [void][System.Diagnostics.Process]::Start($psi)
                        $launched = $true
                    } catch {}
                }
                if (-not $launched) {
                    Start-Process explorer.exe -ArgumentList "shell:AppsFolder\$($app.Pfn)!$($app.AppId)"
                }
            } else {
                $psi = New-Object System.Diagnostics.ProcessStartInfo
                $psi.FileName = $app.Exe
                $psi.UseShellExecute = $false
                if ($psi.EnvironmentVariables.ContainsKey('CODEX_ELECTRON_USER_DATA_PATH')) {
                    $psi.EnvironmentVariables.Remove('CODEX_ELECTRON_USER_DATA_PATH')
                }
                [void][System.Diagnostics.Process]::Start($psi)
            }
            return $true
        } catch {
            Show-Toast "Не удалось запустить Codex: $($_.Exception.Message)" -IsError
            return $false
        }
    }

    if (-not (Test-Path $ce.CodexHome)) {
        try { New-Item -ItemType Directory -Force $ce.CodexHome | Out-Null }
        catch { Show-Toast "Не удалось создать папку CODEX_HOME: $($_.Exception.Message)" -IsError; return $false }
    }
    $ud = if ($ce.UserDataDir) { $ce.UserDataDir } else { Join-Path $script:CodexUserDataRoot $ce.Name }
    try { $ud = [IO.Path]::GetFullPath($ud).TrimEnd('\') } catch { $ud = $ud.TrimEnd('\') }
    try { New-Item -ItemType Directory -Force $ud | Out-Null } catch {}

    try {
        # Для изоляции userData и CODEX_HOME в Codex Desktop (Electron) нужны оба параметра:
        # CODEX_ELECTRON_USER_DATA_PATH (иначе app.setPath('userData', ...) перезапишет --user-data-dir) и --user-data-dir.
        $directExe = if ($app.Mode -eq 'exe') { $app.Exe } elseif ($app.AliasExe -and (Test-Path $app.AliasExe)) { $app.AliasExe } else { '' }
        if ($directExe) {
            try {
                $psi = New-Object System.Diagnostics.ProcessStartInfo
                $psi.FileName = $directExe
                $psi.Arguments = "--user-data-dir=`"$ud`""
                $psi.UseShellExecute = $false
                $psi.EnvironmentVariables['CODEX_HOME'] = $ce.CodexHome
                $psi.EnvironmentVariables['CODEX_ELECTRON_USER_DATA_PATH'] = $ud
                [void][System.Diagnostics.Process]::Start($psi)
                return $true
            } catch {
                if ($app.Mode -ne 'msix' -or -not $app.Exe) { throw }
            }
        }
        if (-not $app.Exe) { Show-Toast 'Не найден исполняемый файл внутри пакета OpenAI.Codex.' -IsError; return $false }
        $vbs = Join-Path $script:TempDir 'codex-launch.vbs'
        $vbsCode = @'
Set sh = CreateObject("WScript.Shell")
Set env = sh.Environment("Process")
exe = WScript.Arguments(0)
codexHome = WScript.Arguments(1)
userData = WScript.Arguments(2)
env("CODEX_HOME") = codexHome
env("CODEX_ELECTRON_USER_DATA_PATH") = userData
sh.Run """" & exe & """ --user-data-dir=""" & userData & """", 1, False
'@
        [IO.File]::WriteAllText($vbs, $vbsCode, [Text.Encoding]::Default)
        $wArgs = "//B //Nologo `"$vbs`" `"$($app.Exe)`" `"$($ce.CodexHome)`" `"$ud`""
        Invoke-CommandInDesktopPackage -PackageFamilyName $app.Pfn -AppId $app.AppId -Command 'wscript.exe' -Args $wArgs -ErrorAction Stop
        return $true
    } catch {
        Show-Toast "Не удалось запустить Codex «$($ce.Name)»: $($_.Exception.Message)" -IsError
        return $false
    }
}

function Invoke-CodexStop([string]$id) {
    $pids = if ($id -eq 'codex:__main__') { @($script:CodexMainPids) }
            elseif ($script:CodexRunning.ContainsKey($id)) { @($script:CodexRunning[$id]) }
            else { @() }
    if (-not $pids.Count) { return }
    # На Windows Codex Desktop не завершается по WM_CLOSE (остаётся в трее), поэтому после закрытия окон завершаем дерево процесса
    $closed = Close-Pids $pids
    $killCmds = @($pids | ForEach-Object { "taskkill /PID $_ /T /F" }) -join ' & '
    $cmd = if ($closed -gt 0) { "ping -n 2 127.0.0.1 >nul & $killCmds" } else { $killCmds }
    if (Start-BgCommand 'stopcodex' $id $cmd) {
        $script:Pending[$id] = @{ State = 'stopping'; Since = Get-Date }
        Render
    }
}

function Invoke-Primary([string]$id) {
    $state = Get-State $id
    if ($state -eq 'starting' -or $state -eq 'stopping') { return }

    if ($id -like 'codex:*') {
        if ($state -eq 'running') {
            $pids = if ($id -eq 'codex:__main__') { @($script:CodexMainPids) } else { @($script:CodexRunning[$id]) }
            if (-not (Focus-Pids $pids)) {
                # Если окно Codex свёрнуто в трей, повторный запуск активирует существующий экземпляр (second-instance)
                [void](Invoke-CodexLaunch $id)
            }
            return
        }
        if (Invoke-CodexLaunch $id) {
            $script:Pending[$id] = @{ State = 'starting'; Since = Get-Date }
            Render
        }
        return
    }

    if ($id -eq '__main__') {
        if ($state -eq 'running' -and (Focus-Pids $script:MainPids)) { return }
        if (-not (Test-Path $script:AgyExe)) { Show-Toast "Antigravity не найден: $($script:AgyExe)" -IsError; return }
        try { Start-Process -FilePath $script:AgyExe } catch { Show-Toast "Не удалось запустить Antigravity: $($_.Exception.Message)" -IsError; return }
        if ($state -ne 'running') { $script:Pending['__main__'] = @{ State = 'starting'; Since = Get-Date } }
        Render
        return
    }

    if ($state -eq 'running') {
        if (-not (Focus-Pids @($script:Running[$id]))) { Show-Toast "Окно «$id» не найдено. Возможно, оно свёрнуто в трей." }
        return
    }
    if (Invoke-Pgrav 'launch' $id @('launch', $id)) {
        $script:Pending[$id] = @{ State = 'starting'; Since = Get-Date }
        Render
    }
}

# Закрываем окна аккаунта, как крестиком: Antigravity сам завершит language server и успеет
# спросить про несохранённые файлы. `pgrav stop` (taskkill /T без /F) здесь не срабатывает —
# фоновые процессы Electron так не закрываются. Принудительно — только если окон нет вовсе.
function Invoke-Stop([string]$id) {
    if ($id -like 'codex:*') { Invoke-CodexStop $id; return }
    if ($id -eq '__main__') { Stop-Main; return }
    $ok = $true
    if ((Close-Pids @($script:Running[$id])) -eq 0) { $ok = Invoke-Pgrav 'stop' $id @('stop', $id, '--force') }
    if ($ok) {
        $script:Pending[$id] = @{ State = 'stopping'; Since = Get-Date }
        Render
    }
}

function Get-DefaultBrowserExe {
    try {
        $progId = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\Shell\Associations\UrlAssociations\https\UserChoice' -ErrorAction SilentlyContinue).ProgId
        if (-not $progId) { return $null }
        $cmd = (Get-ItemProperty "Registry::HKEY_CLASSES_ROOT\$progId\shell\open\command" -ErrorAction SilentlyContinue).'(default)'
        if (-not $cmd) { return $null }
        if ($cmd -match '^\s*"([^"]+\.exe)"') { return $Matches[1] }
        if ($cmd -match '^\s*(\S+\.exe)\b') { return $Matches[1] }
    } catch {}
    return $null
}

function Get-FirefoxProfileDir([string]$ffRoot) {
    if (-not (Test-Path $ffRoot)) { return $null }
    $ini = Join-Path $ffRoot 'profiles.ini'
    $installPaths = @()
    $profiles = @()
    if (Test-Path $ini) {
        $sec = ''
        $cur = @{}
        foreach ($raw in (Get-Content $ini -Encoding UTF8 -ErrorAction SilentlyContinue)) {
            $line = $raw.Trim()
            if (-not $line -or $line.StartsWith(';')) { continue }
            if ($line -match '^\[(.+)\]$') {
                if ($sec -like 'Profile*' -and $cur.Path) { $profiles += [pscustomobject]$cur }
                elseif ($sec -like 'Install*' -and $cur.Default) { $installPaths += [string]$cur.Default }
                $sec = $Matches[1]; $cur = @{}
            } elseif ($line -match '^([^=]+)=(.*)$') {
                $cur[$Matches[1].Trim()] = $Matches[2].Trim()
            }
        }
        if ($sec -like 'Profile*' -and $cur.Path) { $profiles += [pscustomobject]$cur }
        elseif ($sec -like 'Install*' -and $cur.Default) { $installPaths += [string]$cur.Default }
    }

    foreach ($rel in $installPaths) {
        $cand = if ([IO.Path]::IsPathRooted($rel)) { $rel } else { Join-Path $ffRoot $rel }
        if (Test-Path $cand) { return (Get-Item $cand).FullName }
    }

    $resolved = @(foreach ($pr in $profiles) {
        $cand = if ($pr.IsRelative -eq '0' -or [IO.Path]::IsPathRooted($pr.Path)) { $pr.Path } else { Join-Path $ffRoot $pr.Path }
        if (Test-Path $cand) {
            $ck = Join-Path $cand 'cookies.sqlite'
            [pscustomobject]@{
                Dir     = (Get-Item $cand).FullName
                HasCk   = (Test-Path $ck) -and ((Get-Item $ck).Length -gt 0)
                CkTime  = if (Test-Path $ck) { (Get-Item $ck).LastWriteTime } else { [datetime]::MinValue }
                Default = ($pr.Default -eq '1')
            }
        }
    })
    $withCookies = @($resolved | Where-Object { $_.HasCk } | Sort-Object CkTime -Descending | Select-Object -First 1)
    if ($withCookies.Count) { return $withCookies[0].Dir }
    $defProf = @($resolved | Where-Object { $_.Default } | Select-Object -First 1)
    if ($defProf.Count) { return $defProf[0].Dir }

    $profsDir = Join-Path $ffRoot 'Profiles'
    if (Test-Path $profsDir) {
        $rel = Get-ChildItem $profsDir -Directory -Filter '*.default-release' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($rel) { return $rel.FullName }
        $any = Get-ChildItem $profsDir -Directory -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($any) { return $any.FullName }
    }
    return $null
}

function Test-FirefoxProfileLocked([string]$profDir) {
    $lock = Join-Path $profDir 'parent.lock'
    if (-not (Test-Path $lock)) { return $false }
    try {
        $fs = [IO.File]::Open($lock, 'Open', 'ReadWrite', 'None')
        $fs.Close()
        return $false
    } catch { return $true }
}

# Открывает «только браузер» в окружении аккаунта, не запуская сам Antigravity:
# использует тот же браузер и профиль из home\AppData, через который выполнялся вход в Google,
# а HOME/USERPROFILE/APPDATA/LOCALAPPDATA перенаправлены в home профиля — как при запуске через pgrav.
function Invoke-Browser([string]$id) {
    $p = $script:Profiles | Where-Object { $_.Name -eq $id } | Select-Object -First 1
    if (-not $p) { return }

    $profHome = Join-Path $p.Dir 'home'
    $roaming = Join-Path $profHome 'AppData\Roaming'
    $local = Join-Path $profHome 'AppData\Local'
    foreach ($d in @($roaming, $local)) { New-Item -ItemType Directory -Force $d | Out-Null }

    $ffRoot = Join-Path $roaming 'Mozilla\Firefox'
    $ffProf = Get-FirefoxProfileDir $ffRoot
    $defExe = Get-DefaultBrowserExe
    $ffCandidates = @(
        $(if ($defExe -and ([IO.Path]::GetFileName($defExe) -ieq 'firefox.exe')) { $defExe }),
        (Join-Path $env:ProgramFiles 'Mozilla Firefox\firefox.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Mozilla Firefox\firefox.exe'),
        (Join-Path $env:LOCALAPPDATA 'Mozilla Firefox\firefox.exe')
    )
    $ffExe = $ffCandidates | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1

    $browser = $null
    if ($env:MG_BROWSER_BIN -and (Test-Path $env:MG_BROWSER_BIN)) {
        $browser = $env:MG_BROWSER_BIN
    } elseif ($ffExe -and ($ffProf -or ($defExe -and ([IO.Path]::GetFileName($defExe) -ieq 'firefox.exe')))) {
        $browser = $ffExe
    } else {
        $candidates = @(
            $defExe,
            (Join-Path $env:ProgramFiles 'Google\Chrome\Application\chrome.exe'),
            (Join-Path ${env:ProgramFiles(x86)} 'Google\Chrome\Application\chrome.exe'),
            (Join-Path $env:LOCALAPPDATA 'Google\Chrome\Application\chrome.exe'),
            (Join-Path $env:ProgramFiles 'Microsoft\Edge\Application\msedge.exe'),
            (Join-Path ${env:ProgramFiles(x86)} 'Microsoft\Edge\Application\msedge.exe'),
            $ffExe
        )
        $browser = $candidates | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
    }
    if (-not $browser) { Show-Toast 'Браузер не найден: нужен Firefox, Chrome или Edge.' -IsError; return }

    $exeName = [IO.Path]::GetFileName($browser).ToLowerInvariant()
    if ($exeName -eq 'firefox.exe') {
        if ($ffProf) {
            if (Test-FirefoxProfileLocked $ffProf) {
                # этот виртуальный профиль Firefox уже открыт — открываем новое окно в нём
                $launchArgs = "-profile `"$ffProf`""
            } else {
                $launchArgs = "-no-remote -profile `"$ffProf`""
            }
        } else {
            $launchArgs = '-no-remote'
        }
    } else {
        $stdDir = switch ($exeName) {
            'msedge.exe' { Join-Path $local 'Microsoft\Edge\User Data' }
            'brave.exe'  { Join-Path $local 'BraveSoftware\Brave-Browser\User Data' }
            default      { Join-Path $local 'Google\Chrome\User Data' }
        }
        $legacyDir = Join-Path $p.Dir 'browser-data'
        $dataDir = if (Test-Path (Join-Path $stdDir 'Default')) { $stdDir } elseif (Test-Path (Join-Path $legacyDir 'Default')) { $legacyDir } else { $stdDir }
        New-Item -ItemType Directory -Force $dataDir | Out-Null
        $launchArgs = "--user-data-dir=`"$dataDir`" --no-first-run --no-default-browser-check"
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $browser
    $psi.Arguments = $launchArgs
    $psi.UseShellExecute = $false
    $psi.EnvironmentVariables['HOME'] = $profHome
    $psi.EnvironmentVariables['USERPROFILE'] = $profHome
    $psi.EnvironmentVariables['APPDATA'] = (Get-Item $roaming).FullName
    $psi.EnvironmentVariables['LOCALAPPDATA'] = (Get-Item $local).FullName
    try { [void][System.Diagnostics.Process]::Start($psi) }
    catch { Show-Toast "Не удалось запустить браузер: $($_.Exception.Message)" -IsError }
}

function Stop-Main {
    $ok = $true
    if ((Close-Pids $script:MainPids) -eq 0) {
        foreach ($procId in @($script:MainPids)) {
            if (-not (Start-BgCommand 'stopmain' '__main__' "taskkill /PID $procId /T /F")) { $ok = $false }
        }
    }
    if ($ok) {
        $script:Pending['__main__'] = @{ State = 'stopping'; Since = Get-Date }
        Render
    }
}

function Stop-All {
    if ($script:Provider -eq 'codex') {
        foreach ($ce in @($script:CodexRuntime)) {
            if ((Get-State $ce.Id) -eq 'running') { Invoke-CodexStop $ce.Id }
        }
        return
    }
    if ((Get-State '__main__') -eq 'running') { Stop-Main }
    foreach ($p in $script:Profiles) {
        if ((Get-State $p.Name) -eq 'running') { Invoke-Stop $p.Name }
    }
}

function Set-CodexDescription([string]$name, [string]$text) {
    $found = $false
    foreach ($e in @($script:CodexEnvs)) {
        if ($e.Name -eq $name) { $e.Desc = $text.Trim(); $found = $true; break }
    }
    if (-not $found) {
        $ce = $script:CodexRuntime | Where-Object { $_.Name -eq $name -and -not $_.IsMain } | Select-Object -First 1
        if ($ce) {
            $script:CodexEnvs = @($script:CodexEnvs) + @([pscustomobject]@{
                Name = $ce.Name; Desc = $text.Trim(); CodexHome = $ce.CodexHome; UserDataDir = $ce.UserDataDir; Linked = $ce.Linked
            })
        }
    }
    Save-Cache
    Load-CodexEnvs
    $script:LastSig = ''
    Render
}

function Remove-CodexEnv([string]$name, [bool]$deleteFiles) {
    $ce = $script:CodexRuntime | Where-Object { $_.Name -eq $name -and -not $_.IsMain } | Select-Object -First 1
    $script:CodexEnvs = @($script:CodexEnvs | Where-Object { $_.Name -ne $name })
    $script:Badges.Remove("codex:$name")
    $script:Colors.Remove("codex:$name")
    $script:CodexOrder = @($script:CodexOrder | Where-Object { $_ -ne "codex:$name" })
    if ($deleteFiles -and $ce -and -not $ce.Linked) {
        $profDir = Join-Path $script:CodexProfilesDir $name
        if (Test-Path $profDir) {
            try { Remove-Item $profDir -Recurse -Force -ErrorAction Stop }
            catch { Show-Toast "Отключено, но не удалось удалить папку: $($_.Exception.Message)" -IsError }
        }
        Show-Toast "Профиль Codex «$name» удалён."
    } else {
        Show-Toast "Окружение Codex «$name» отключено (файлы на диске сохранены)."
    }
    Save-Cache
    Load-CodexEnvs
    $script:LastSig = ''
    Render
}

function Set-Description([string]$name, [string]$text) {
    $p = $script:Profiles | Where-Object { $_.Name -eq $name } | Select-Object -First 1
    if (-not $p) { return }
    $file = Join-Path $p.Dir 'profile.json'
    try {
        $meta = Read-TextUtf8 $file | ConvertFrom-Json
        if ($meta.PSObject.Properties['description']) { $meta.description = $text.Trim() }
        else { $meta | Add-Member -NotePropertyName description -NotePropertyValue $text.Trim() }
        $json = $meta | ConvertTo-Json -Depth 6
        # pgrav читает profile.json в системной кодировке, поэтому не-ASCII пишем как \uXXXX (так же делает json.dump)
        $sb = New-Object Text.StringBuilder
        foreach ($ch in $json.ToCharArray()) {
            if ([int]$ch -gt 127) { [void]$sb.AppendFormat('\u{0:x4}', [int]$ch) } else { [void]$sb.Append($ch) }
        }
        [IO.File]::WriteAllText($file, $sb.ToString(), (New-Object Text.UTF8Encoding($false)))
        Start-StatusQuery
    } catch { Show-Toast "Не удалось сохранить подпись: $($_.Exception.Message)" -IsError }
}

# --- меню профиля ----------------------------------------------------------------------
function New-MenuItem([string]$header, [string]$glyph, [string]$action, [string]$color) {
    $mi = New-Object Windows.Controls.MenuItem
    $mi.Style = $Window.FindResource('MenuItemStyle')
    $mi.Header = $header
    $mi.Tag = $glyph
    $mi.CommandParameter = $action
    if ($color) { $mi.Foreground = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($color)) }
    $mi.Add_Click({ param($s, $e) Invoke-MenuAction ([string]$s.CommandParameter) })
    return $mi
}

function Show-ProfileMenu($button) {
    if (-not $button -or -not [Windows.PresentationSource]::FromVisual($button)) { return }
    if ($script:ActiveMenu -and $script:ActiveMenu.IsOpen) { $script:ActiveMenu.IsOpen = $false }

    $id = [string]$button.Tag
    $script:MenuTarget = $id
    $state = Get-State $id
    $menu = New-Object Windows.Controls.ContextMenu
    $menu.Style = $Window.FindResource('MenuStyle')
    [void]$menu.Items.Add((New-MenuItem 'Статистика' ([string][char]0xE9D2) 'stats'))
    if ($state -eq 'running') { [void]$menu.Items.Add((New-MenuItem 'Закрыть' ([string][char]0xE71A) 'stop')) }
    [void]$menu.Items.Add((New-MenuItem 'Настройки…' ([string][char]0xE713) 'settings'))
    if ($id -like 'codex:*') {
        $ce = $script:CodexRuntime | Where-Object { $_.Id -eq $id } | Select-Object -First 1
        if ($ce -and -not $ce.IsMain) {
            [void]$menu.Items.Add((New-MenuItem 'Подпись…' ([string][char]0xE70F) 'desc'))
        }
        [void]$menu.Items.Add((New-MenuItem 'Папка CODEX_HOME' ([string][char]0xE8B7) 'folder'))
        if ($ce -and -not $ce.IsMain) {
            [void]$menu.Items.Add((New-MenuItem 'Папка данных окна' ([string][char]0xE8B7) 'userdata'))
            $rmTitle = if ($ce.Linked) { 'Отключить…' } else { 'Удалить…' }
            [void]$menu.Items.Add((New-MenuItem $rmTitle ([string][char]0xE74D) 'delete' '#E08161'))
        }
    } elseif ($id -eq '__main__') {
        [void]$menu.Items.Add((New-MenuItem 'Логи' ([string][char]0xE9F9) 'logs'))
        [void]$menu.Items.Add((New-MenuItem 'Папка данных' ([string][char]0xE8B7) 'folder'))
    } else {
        [void]$menu.Items.Add((New-MenuItem 'Браузер' ([string][char]0xE774) 'browser'))
        [void]$menu.Items.Add((New-MenuItem 'Подпись…' ([string][char]0xE70F) 'desc'))
        [void]$menu.Items.Add((New-MenuItem 'Логи' ([string][char]0xE9F9) 'logs'))
        [void]$menu.Items.Add((New-MenuItem 'Папка профиля' ([string][char]0xE8B7) 'folder'))
        [void]$menu.Items.Add((New-MenuItem 'Удалить…' ([string][char]0xE74D) 'delete' '#E08161'))
    }
    $menu.PlacementTarget = $button
    $menu.Placement = [Windows.Controls.Primitives.PlacementMode]::Bottom
    $menu.HorizontalOffset = -148
    $menu.VerticalOffset = 4
    $button.ContextMenu = $menu
    $script:ActiveMenu = $menu
    $menu.Add_Closed({
        param($s, $e)
        if ($s.PlacementTarget) { $s.PlacementTarget.ContextMenu = $null }
        if ($script:ActiveMenu -eq $s) { $script:ActiveMenu = $null }
        Render
    })
    $menu.IsOpen = $true
}

function Invoke-MenuAction([string]$action) {
    $id = $script:MenuTarget
    if ($action -eq 'stats') { Show-Stats $id; return }
    if ($action -eq 'settings') { Show-AccountSettings $id; return }
    if ($id -like 'codex:*') {
        $ce = $script:CodexRuntime | Where-Object { $_.Id -eq $id } | Select-Object -First 1
        if (-not $ce) { return }
        switch ($action) {
            'stop' { Invoke-CodexStop $id }
            'desc' { Show-Dialog -Title 'Подпись окружения Codex' -Text "Как подписать «$($ce.Name)» в списке." -OkText 'Сохранить' -InputValue $ce.Desc -Action @{ Kind = 'codexdesc'; Name = $ce.Name } }
            'folder' {
                if (Test-Path $ce.CodexHome) { Start-Process explorer.exe -ArgumentList "`"$($ce.CodexHome)`"" }
                else { Show-Toast "Папка не найдена: $($ce.CodexHome)" -IsError }
            }
            'userdata' {
                if ($ce.UserDataDir -and (Test-Path $ce.UserDataDir)) { Start-Process explorer.exe -ArgumentList "`"$($ce.UserDataDir)`"" }
                else { Show-Toast 'Папка данных окна ещё не создана — появится после первого запуска.' }
            }
            'delete' {
                if ((Get-State $id) -ne 'stopped') { Show-Toast "Сначала остановите «$($ce.Name)»." -IsError; return }
                if ($ce.Linked) {
                    Show-Dialog -Title "Отключить «$($ce.Name)»?" -Text "Окружение будет убрано из списка MultiGravity. Файлы в «$($ce.CodexHome)» останутся нетронутыми." -OkText 'Отключить' -Danger -Action @{ Kind = 'codexunlink'; Name = $ce.Name }
                } else {
                    Show-Dialog -Title "Удалить «$($ce.Name)»?" -Text 'Будут удалены все данные этого профиля Codex из .codex-profiles: auth.json, сессии и настройки. Это нельзя отменить.' -OkText 'Удалить' -Danger -Action @{ Kind = 'codexdelete'; Name = $ce.Name }
                }
            }
        }
        return
    }
    if ($id -eq '__main__') {
        switch ($action) {
            'stop'   { Stop-Main }
            'logs'   { Start-Process explorer.exe -ArgumentList "`"$(Join-Path $env:APPDATA 'Antigravity\logs')`"" }
            'folder' { Start-Process explorer.exe -ArgumentList "`"$(Join-Path $env:USERPROFILE '.gemini\antigravity')`"" }
        }
        return
    }
    $p = $script:Profiles | Where-Object { $_.Name -eq $id } | Select-Object -First 1
    if (-not $p) { return }
    switch ($action) {
        'stop'   { Invoke-Stop $id }
        'browser' { Invoke-Browser $id }
        'desc'   { Show-Dialog -Title 'Подпись профиля' -Text "Как подписать «$id» в списке, например почта аккаунта." -OkText 'Сохранить' -InputValue $p.Desc -Action @{ Kind = 'desc'; Name = $id } }
        'logs'   {
            $logs = Join-Path $p.Dir 'data\logs'
            if (-not (Test-Path $logs)) { $logs = Join-Path $p.Dir 'logs' }
            Start-Process explorer.exe -ArgumentList "`"$logs`""
        }
        'folder' { Start-Process explorer.exe -ArgumentList "`"$($p.Dir)`"" }
        'delete' {
            if ((Get-State $id) -ne 'stopped') { Show-Toast "Сначала остановите «$id»." -IsError; return }
            Show-Dialog -Title "Удалить «$id»?" -Text 'Будут удалены все данные профиля: вход в Google, история чатов и настройки. Это нельзя отменить.' -OkText 'Удалить' -Danger -Action @{ Kind = 'delete'; Name = $id }
        }
    }
}

# --- статистика -------------------------------------------------------------------------
$FragmentNs = 'xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"'

function Add-StatsXaml([string]$inner) {
    [void]$StatsBody.Children.Add([Windows.Markup.XamlReader]::Parse("<StackPanel $FragmentNs>$inner</StackPanel>"))
}

function Format-Num([double]$v) {
    if ($v -ge 1e9) { return ('{0:0.#} млрд' -f ($v / 1e9)) }
    if ($v -ge 1e6) { return ('{0:0.#} млн' -f ($v / 1e6)) }
    if ($v -ge 1e4) { return ('{0:0} тыс.' -f ($v / 1e3)) }
    if ($v -ge 1e3) { return ('{0:0.#} тыс.' -f ($v / 1e3)) }
    return ('{0:0}' -f $v)
}

function Format-ExactNum([double]$v) {
    $inv = [Globalization.CultureInfo]::InvariantCulture
    return ([math]::Max(0.0, [math]::Round($v))).ToString('#,0', $inv).Replace(',', ' ')
}

function Format-Minutes([double]$min) {
    if ($min -lt 1) { return 'меньше минуты' }
    $m = [int][math]::Round($min)
    if ($m -lt 60) { return "$m мин" }
    $h = [int][math]::Floor($m / 60); $r = $m % 60
    if ($r) { return "$h ч $r мин" } else { return "$h ч" }
}

function Format-Secs([double]$s) {
    if ($s -lt 60) { return ('{0:0.#} с' -f $s) }
    return (Format-Minutes ($s / 60))
}

function Format-Usd([double]$v) {
    $inv = [Globalization.CultureInfo]::InvariantCulture
    if ($v -lt 0.005) { return '$0.00' }
    if ($v -lt 1000.0) { return ('$' + $v.ToString('0.00', $inv)) }
    return ('$' + $v.ToString('#,0', $inv).Replace(',', ' '))
}

# Примерные публичные тарифы API ($ за 1 млн токенов: вход, чтение кеша, запись кеша, выход)
function Get-ModelPricing([string]$enum, [string]$name) {
    $lbl = Get-ModelLabel $enum $name
    $k = "$lbl $name $enum".ToLowerInvariant()
    $r = $null
    if ($k -match 'gemini.*4.*neon|\bneon\b') {
        $r = @{ In = 3.00; Cache = 0.15; Cw = 0.00; Out = 15.00; Approx = $false }
    } elseif ($k -match 'gemini.*4.*(carbon|argon|pro)') {
        $r = @{ In = 2.00; Cache = 0.20; Cw = 0.00; Out = 10.00; Approx = $false }
    } elseif ($k -match 'gemini.*4.*hydrogen') {
        $r = @{ In = 1.50; Cache = 0.15; Cw = 0.00; Out = 7.50; Approx = $false }
    } elseif ($k -match 'gemini.*4') {
        $r = @{ In = 2.00; Cache = 0.20; Cw = 0.00; Out = 10.00; Approx = $false }
    } elseif ($k -match 'flash[- ]?lite') {
        $r = @{ In = 0.25; Cache = 0.025; Cw = 0.00; Out = 1.50; Approx = $false }
    } elseif ($k -match 'gemini.*(3\.8|3\.7|3\.6|3\.5|3\.0|\b3\b).*flash') {
        $r = @{ In = 0.75; Cache = 0.075; Cw = 0.00; Out = 3.75; Approx = $false }
    } elseif ($k -match 'gemini.*(3\.1|3\.0|\b3\b).*pro') {
        $r = @{ In = 2.00; Cache = 0.20; Cw = 0.00; Out = 12.00; Approx = $false }
    } elseif ($k -match 'gemini.*2\.5.*pro') {
        $r = @{ In = 1.25; Cache = 0.125; Cw = 0.00; Out = 10.00; Approx = $false }
    } elseif ($k -match 'gemini.*2\.5.*flash') {
        $r = @{ In = 0.30; Cache = 0.03; Cw = 0.00; Out = 2.50; Approx = $false }
    } elseif ($k -match 'gemini.*pro') {
        $r = @{ In = 2.00; Cache = 0.20; Cw = 0.00; Out = 12.00; Approx = $false }
    } elseif ($k -match 'gemini.*flash') {
        $r = @{ In = 0.50; Cache = 0.05; Cw = 0.00; Out = 3.00; Approx = $false }
    } elseif ($k -match 'gemini') {
        $r = @{ In = 1.50; Cache = 0.15; Cw = 0.00; Out = 7.50; Approx = $false }
    } elseif ($k -match 'opus.*(5\.5|5-5)') {
        $r = @{ In = 4.00; Cache = 0.20; Cw = 5.00; Out = 20.00; Approx = $false }
    } elseif ($k -match 'opus.*(4\.0|4\.1|4-0|4-1)') {
        $r = @{ In = 15.00; Cache = 1.50; Cw = 18.75; Out = 75.00; Approx = $false }
    } elseif ($k -match 'opus') {
        $r = @{ In = 5.00; Cache = 0.50; Cw = 6.25; Out = 25.00; Approx = $false }
    } elseif ($k -match 'sonnet.*(5\.5|5-5)') {
        $r = @{ In = 2.00; Cache = 0.10; Cw = 2.50; Out = 10.00; Approx = $false }
    } elseif ($k -match 'sonnet') {
        $r = @{ In = 3.00; Cache = 0.30; Cw = 3.75; Out = 15.00; Approx = $false }
    } elseif ($k -match 'haiku') {
        $r = @{ In = 1.00; Cache = 0.10; Cw = 1.25; Out = 5.00; Approx = $false }
    } elseif ($k -match 'claude') {
        $r = @{ In = 3.00; Cache = 0.30; Cw = 3.75; Out = 15.00; Approx = $false }
    } elseif ($k -match 'gpt-oss.*20b') {
        $r = @{ In = 0.07; Cache = 0.02; Cw = 0.00; Out = 0.30; Approx = $false }
    } elseif ($k -match 'gpt-oss') {
        $r = @{ In = 0.15; Cache = 0.04; Cw = 0.00; Out = 0.60; Approx = $false }
    } elseif ($k -match 'gpt-6.*astra') {
        $r = @{ In = 10.00; Cache = 1.00; Cw = 0.00; Out = 50.00; Approx = $false }
    } elseif ($k -match 'gpt-6.*luna') {
        $r = @{ In = 0.10; Cache = 0.01; Cw = 0.00; Out = 0.50; Approx = $false }
    } elseif ($k -match 'gpt-6') {
        $r = @{ In = 2.00; Cache = 0.10; Cw = 0.00; Out = 10.00; Approx = $false }
    } elseif ($k -match 'gpt-5.*pro') {
        $r = @{ In = 15.00; Cache = 1.50; Cw = 0.00; Out = 120.00; Approx = $false }
    } elseif ($k -match 'gpt-5.*nano') {
        $r = @{ In = 0.05; Cache = 0.005; Cw = 0.00; Out = 0.40; Approx = $false }
    } elseif ($k -match 'gpt-5.*mini') {
        $r = @{ In = 0.25; Cache = 0.025; Cw = 0.00; Out = 2.00; Approx = $false }
    } elseif ($k -match 'gpt-5|codex') {
        $r = @{ In = 1.25; Cache = 0.125; Cw = 0.00; Out = 10.00; Approx = $false }
    } elseif ($k -match 'o3-pro') {
        $r = @{ In = 20.00; Cache = 2.00; Cw = 0.00; Out = 80.00; Approx = $false }
    } elseif ($k -match 'o3-mini|o4-mini') {
        $r = @{ In = 1.10; Cache = 0.275; Cw = 0.00; Out = 4.40; Approx = $false }
    } elseif ($k -match '\bo3\b') {
        $r = @{ In = 2.00; Cache = 0.50; Cw = 0.00; Out = 8.00; Approx = $false }
    } elseif ($k -match 'gpt-4\.1.*nano') {
        $r = @{ In = 0.10; Cache = 0.025; Cw = 0.00; Out = 0.40; Approx = $false }
    } elseif ($k -match 'gpt-4\.1.*mini') {
        $r = @{ In = 0.40; Cache = 0.10; Cw = 0.00; Out = 1.60; Approx = $false }
    } elseif ($k -match 'gpt-4\.1') {
        $r = @{ In = 2.00; Cache = 0.50; Cw = 0.00; Out = 8.00; Approx = $false }
    } elseif ($k -match 'gpt-4o.*mini') {
        $r = @{ In = 0.15; Cache = 0.075; Cw = 0.00; Out = 0.60; Approx = $false }
    } elseif ($k -match 'gpt-4o') {
        $r = @{ In = 2.50; Cache = 1.25; Cw = 0.00; Out = 10.00; Approx = $false }
    } else {
        $r = @{ In = 1.50; Cache = 0.15; Cw = 0.00; Out = 7.50; Approx = $true }
    }
    return [pscustomobject]$r
}

function Get-TokenCost([double]$inTok, [double]$cacheTok, [double]$cwTok, [double]$outTok, $rate) {
    $cIn = ($inTok / 1e6) * $rate.In
    $cCache = ($cacheTok / 1e6) * $rate.Cache
    $cCw = ($cwTok / 1e6) * $rate.Cw
    $cOut = ($outTok / 1e6) * $rate.Out
    return [pscustomobject]@{
        Total = ($cIn + $cCache + $cCw + $cOut)
        In    = $cIn
        Cache = $cCache
        Cw    = $cCw
        Out   = $cOut
    }
}

function Get-ModelLabel([string]$enum, [string]$name) {
    if ($script:ModelLabels.ContainsKey($enum)) { return $script:ModelLabels[$enum] }
    if ($name) { return $name }
    return $enum
}

function Split-ModelGroup([string]$label) {
    $grp = $null; $lvl = ''
    if ($label -match '^gemini-(\d+(?:\.\d+)?)-([a-z]+)-tiered$') {
        $ti = (Get-Culture).TextInfo.ToTitleCase($Matches[2])
        $grp = "Gemini $($Matches[1]) $ti"; $lvl = 'Tiered'
    } elseif ($label -match '^(.*?)\s*\(([^()]+)\)\s*$') {
        $grp = $Matches[1].Trim(); $lvl = $Matches[2].Trim()
    } else {
        $grp = $label.Trim()
    }
    # «Gemini 4 Hydrogen» и «Gemini Hydrogen» — одна и та же модель, имя зависит от источника названия
    $grp = $grp -replace '^(Gemini)\s+\d+(?:\.\d+)?\s+(Hydrogen|Neon|Carbon|Argon)\b', '$1 $2'
    return [pscustomobject]@{ Group = $grp; Level = $lvl }
}

function Add-StatsSectionHeader([string]$title, [string]$key) {
    if (-not $script:StatsViews) { $script:StatsViews = @{} }
    $view = if ($script:StatsViews[$key] -eq 'candle') { 'candle' } else { 'list' }
    $hdrGrid = New-Object Windows.Controls.Grid
    $hdrGrid.Margin = [Windows.Thickness]::new(2, 10, 0, 6)
    $hc0 = New-Object Windows.Controls.ColumnDefinition; $hc0.Width = New-Object Windows.GridLength (1, [Windows.GridUnitType]::Star)
    $hc1 = New-Object Windows.Controls.ColumnDefinition; $hc1.Width = [Windows.GridLength]::Auto
    [void]$hdrGrid.ColumnDefinitions.Add($hc0); [void]$hdrGrid.ColumnDefinitions.Add($hc1)
    $hTitle = New-Object Windows.Controls.TextBlock
    $hTitle.Text = $title; $hTitle.FontSize = 12; $hTitle.Foreground = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#A2A19C')); $hTitle.VerticalAlignment = 'Center'
    [void]$hdrGrid.Children.Add($hTitle)
    $hChips = New-Object Windows.Controls.StackPanel
    $hChips.Orientation = 'Horizontal'
    [Windows.Controls.Grid]::SetColumn($hChips, 1)
    $selHex = if ($script:StatsProvider -eq 'codex') { '#11372A' } else { $script:Theme.Tint }
    foreach ($vc in @(@('list', 'Список'), @('candle', 'Свечи'))) {
        $vSel = ($vc[0] -eq $view)
        $vb = New-Object Windows.Controls.Border
        $vb.Tag = "$key|$($vc[0])"; $vb.Cursor = 'Hand'; $vb.CornerRadius = [Windows.CornerRadius]::new(6)
        $vb.Padding = [Windows.Thickness]::new(8, 2, 8, 2); $vb.Margin = [Windows.Thickness]::new(2, 0, 0, 0)
        $vb.Background = if ($vSel) { New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($selHex)) } else { [Windows.Media.Brushes]::Transparent }
        $vt = New-Object Windows.Controls.TextBlock
        $vt.Text = $vc[1]; $vt.FontSize = 11
        $vt.Foreground = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($(if ($vSel) { '#FFFFFF' } else { '#A2A19C' })))
        $vb.Child = $vt
        $vb.Add_MouseLeftButtonUp({ param($s, $e) $p = ([string]$s.Tag).Split('|'); $script:StatsViews[$p[0]] = $p[1]; Render-Stats; $e.Handled = $true })
        [void]$hChips.Children.Add($vb)
    }
    [void]$hdrGrid.Children.Add($hChips)
    [void]$StatsBody.Children.Add($hdrGrid)
    return $view
}

function Get-NiceMax([double]$v) {
    if ($v -le 0) { return 1.0 }
    $exp = [math]::Floor([math]::Log10($v))
    $pow = [math]::Pow(10.0, $exp)
    $frac = $v / $pow
    $nice = if ($frac -le 1.0) { 1.0 }
            elseif ($frac -le 1.2) { 1.2 }
            elseif ($frac -le 1.6) { 1.6 }
            elseif ($frac -le 2.0) { 2.0 }
            elseif ($frac -le 2.4) { 2.4 }
            elseif ($frac -le 3.2) { 3.2 }
            elseif ($frac -le 4.0) { 4.0 }
            elseif ($frac -le 6.0) { 6.0 }
            elseif ($frac -le 8.0) { 8.0 }
            else { 10.0 }
    return ($nice * $pow)
}

function Update-CandleDetail($ctx) {
    if (-not $ctx) { return }
    foreach ($c in $ctx.Cols) {
        $isSel = ([string]$c.Key -eq $ctx.Sel)
        $colHex = if ($isSel) { [string]$c.ActiveHex } else { [string]$c.DimHex }
        $c.Bar.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($colHex))
        $c.Label.Foreground = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($(if ($isSel) { '#FFFFFF' } else { '#7C7C74' })))
        $c.Label.FontWeight = if ($isSel) { 'SemiBold' } else { 'Normal' }
        $c.Val.Visibility = if ($isSel) { 'Visible' } else { 'Collapsed' }
    }
    $ctx.Host.Children.Clear()
    if ($ctx.Sel -and $ctx.Cards.Contains($ctx.Sel)) {
        [void]$ctx.Host.Children.Add([Windows.Markup.XamlReader]::Parse("<StackPanel $FragmentNs>$($ctx.Cards[$ctx.Sel])</StackPanel>"))
    }
}

# items: Key, Label, Tok, ValText, Hex, Tip; cards: ordered map Key -> XAML карточки
function Add-StatsCandles($items, $cards, [string]$id) {
    if (-not $script:StatsSel) { $script:StatsSel = @{} }
    $arr = @($items)
    $n = $arr.Count
    $maxTok = ($arr | ForEach-Object { [double]$_.Tok } | Measure-Object -Maximum).Maximum
    $yMax = Get-NiceMax $maxTok
    $plotH = 124
    $useScroll = ($n -gt 6)
    $colW = 54
    $sel = [string]$script:StatsSel[$id]
    if (-not $cards.Contains($sel)) { $sel = [string]$arr[0].Key }
    $ctx = [pscustomobject]@{ Host = $null; Cards = $cards; Cols = @(); Sel = $sel; Id = $id }

    $outer = New-Object Windows.Controls.Border
    $outer.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#181816'))
    $outer.BorderBrush = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#292927'))
    $outer.BorderThickness = [Windows.Thickness]::new(1); $outer.CornerRadius = [Windows.CornerRadius]::new(10)
    $outer.Padding = [Windows.Thickness]::new(10, 10, 12, 8); $outer.Margin = [Windows.Thickness]::new(0, 0, 0, 8)

    $chartGrid = New-Object Windows.Controls.Grid
    $cc0 = New-Object Windows.Controls.ColumnDefinition; $cc0.Width = [Windows.GridLength]::Auto
    $cc1 = New-Object Windows.Controls.ColumnDefinition; $cc1.Width = New-Object Windows.GridLength (1, [Windows.GridUnitType]::Star)
    [void]$chartGrid.ColumnDefinitions.Add($cc0); [void]$chartGrid.ColumnDefinitions.Add($cc1)

    # Левая ось Y (закреплена при горизонтальной прокрутке)
    $yCanvas = New-Object Windows.Controls.Canvas
    $yCanvas.Width = 46; $yCanvas.Height = $plotH; $yCanvas.VerticalAlignment = 'Top'
    $yCanvas.Margin = [Windows.Thickness]::new(0, 14, 8, 24)
    $yBr = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#7C7C74'))
    for ($k = 0; $k -le 4; $k++) {
        $yv = $yMax * (4 - $k) / 4.0
        $yt = New-Object Windows.Controls.TextBlock
        $yt.Text = if ($k -eq 4) { '0' } else { Format-Num $yv }
        $yt.FontSize = 9.5; $yt.Foreground = $yBr; $yt.Width = 46; $yt.TextAlignment = 'Right'
        [Windows.Controls.Canvas]::SetTop($yt, ($k * $plotH / 4.0) - 7)
        [void]$yCanvas.Children.Add($yt)
    }
    [void]$chartGrid.Children.Add($yCanvas)

    $sv = New-Object Windows.Controls.ScrollViewer
    $sv.HorizontalScrollBarVisibility = if ($useScroll) { 'Auto' } else { 'Disabled' }; $sv.VerticalScrollBarVisibility = 'Disabled'; $sv.Focusable = $false
    [Windows.Controls.Grid]::SetColumn($sv, 1)
    # колесо мыши всегда листает только страницу по вертикали; свечи прокручиваются горизонтальным ползунком
    $sv.Add_PreviewMouseWheel({
        param($s, $e)
        $e.Handled = $true
        $ev = New-Object Windows.Input.MouseWheelEventArgs ($e.MouseDevice, $e.Timestamp, $e.Delta)
        $ev.RoutedEvent = [Windows.UIElement]::MouseWheelEvent
        $ev.Source = $s
        ([Windows.UIElement]$s.Parent).RaiseEvent($ev)
    })

    $plotWrap = New-Object Windows.Controls.Grid
    $plotWrap.Margin = [Windows.Thickness]::new(0, 14, 0, 2)
    $pr0 = New-Object Windows.Controls.RowDefinition; $pr0.Height = New-Object Windows.GridLength $plotH
    $pr1 = New-Object Windows.Controls.RowDefinition; $pr1.Height = New-Object Windows.GridLength 24
    [void]$plotWrap.RowDefinitions.Add($pr0); [void]$plotWrap.RowDefinitions.Add($pr1)

    # Горизонтальные пунктирные линии сетки (как в Daily Activity)
    $hGrid = New-Object Windows.Controls.Grid
    $hGrid.IsHitTestVisible = $false
    $dashH = New-Object Windows.Media.DoubleCollection; [void]$dashH.Add(2); [void]$dashH.Add(3)
    $gridBr = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#262522'))
    for ($k = 0; $k -lt 4; $k++) {
        $hr = New-Object Windows.Controls.RowDefinition; $hr.Height = New-Object Windows.GridLength (1, [Windows.GridUnitType]::Star)
        [void]$hGrid.RowDefinitions.Add($hr)
        $hl = New-Object Windows.Shapes.Rectangle
        $hl.Height = 1; $hl.VerticalAlignment = 'Top'; $hl.HorizontalAlignment = 'Stretch'
        $hl.Stroke = $gridBr; $hl.StrokeThickness = 1; $hl.StrokeDashArray = $dashH; $hl.SnapsToDevicePixels = $true
        [Windows.Controls.Grid]::SetRow($hl, $k)
        [void]$hGrid.Children.Add($hl)
    }
    [Windows.Controls.Grid]::SetRow($hGrid, 0)
    [void]$plotWrap.Children.Add($hGrid)

    # Сплошная базовая ось X (y = 0)
    $baseAxis = New-Object Windows.Controls.Border
    $baseAxis.Height = 1; $baseAxis.VerticalAlignment = 'Bottom'; $baseAxis.IsHitTestVisible = $false; $baseAxis.SnapsToDevicePixels = $true
    $baseAxis.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#3F3F3F'))
    [Windows.Controls.Grid]::SetRow($baseAxis, 0)
    [void]$plotWrap.Children.Add($baseAxis)

    if ($useScroll) {
        $rowSp = New-Object Windows.Controls.StackPanel
        $rowSp.Orientation = 'Horizontal'
    } else {
        $rowSp = New-Object Windows.Controls.Primitives.UniformGrid
        $rowSp.Rows = 1; $rowSp.Columns = [math]::Max($n, 1)
    }
    [Windows.Controls.Grid]::SetRow($rowSp, 0)
    [Windows.Controls.Grid]::SetRowSpan($rowSp, 2)

    $vGridBr = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#21211F'))
    $hvBr = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#1E1E1C'))
    $valBr = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#D7D4CD'))
    $cols = @()

    foreach ($it in $arr) {
        $ch = if ($yMax -gt 0 -and [double]$it.Tok -gt 0) { [math]::Max(3.0, [math]::Round($plotH * [double]$it.Tok / $yMax)) } else { 2.0 }
        $isCdxBar = ([string]$it.Hex -eq '#22BC88')
        $dimHex = if ($isCdxBar) { '#195E46' } else { $script:Theme.Dim }

        $colB = New-Object Windows.Controls.Border
        if ($useScroll) { $colB.Width = $colW }
        $colB.Tag = [string]$it.Key; $colB.Cursor = 'Hand'; $colB.DataContext = $ctx
        $colB.Background = [Windows.Media.Brushes]::Transparent
        $colB.ToolTip = [string]$it.Tip
        $colB.Add_MouseEnter({ param($s, $e) $s.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#1E1E1C')) })
        $colB.Add_MouseLeave({ param($s, $e) $s.Background = [Windows.Media.Brushes]::Transparent })

        $cg = New-Object Windows.Controls.Grid
        $r0 = New-Object Windows.Controls.RowDefinition; $r0.Height = New-Object Windows.GridLength $plotH
        $r1 = New-Object Windows.Controls.RowDefinition; $r1.Height = New-Object Windows.GridLength 24
        [void]$cg.RowDefinitions.Add($r0); [void]$cg.RowDefinitions.Add($r1)

        # Тонкая вертикальная пунктирная направляющая
        $vl = New-Object Windows.Shapes.Rectangle
        $vl.Width = 1; $vl.HorizontalAlignment = 'Center'; $vl.VerticalAlignment = 'Stretch'; $vl.IsHitTestVisible = $false
        $vl.Stroke = $vGridBr; $vl.StrokeThickness = 1; $vl.StrokeDashArray = $dashH; $vl.SnapsToDevicePixels = $true
        [Windows.Controls.Grid]::SetRow($vl, 0)
        [void]$cg.Children.Add($vl)

        # Столбик (ровный низ на оси + мягкое скругление только сверху) + подпись значения для выбранного
        $barStack = New-Object Windows.Controls.StackPanel
        $barStack.VerticalAlignment = 'Bottom'; $barStack.HorizontalAlignment = 'Center'
        $barStack.Margin = [Windows.Thickness]::new(0, -18, 0, 1)
        $vTb = New-Object Windows.Controls.TextBlock
        $vTb.Text = [string]$it.ValText; $vTb.FontSize = 9.5; $vTb.Foreground = $valBr
        $vTb.HorizontalAlignment = 'Center'; $vTb.Margin = [Windows.Thickness]::new(0, 0, 0, 3)
        $vTb.Visibility = 'Collapsed'; $vTb.IsHitTestVisible = $false
        [void]$barStack.Children.Add($vTb)

        $candle = New-Object Windows.Controls.Border
        $candle.Width = 18; $candle.Height = $ch; $candle.HorizontalAlignment = 'Center'
        $candle.CornerRadius = [Windows.CornerRadius]::new(3, 3, 0, 0)
        $candle.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($dimHex))
        [void]$barStack.Children.Add($candle)
        [Windows.Controls.Grid]::SetRow($barStack, 0)
        [void]$cg.Children.Add($barStack)

        # Горизонтальная подпись по оси X
        $shortLbl = ([string]$it.Label) -replace '^.+\s·\s(Основной)$', '$1'
        $lTb = New-Object Windows.Controls.TextBlock
        $lTb.Text = $shortLbl; $lTb.FontSize = 9.5; $lTb.Foreground = $yBr
        $lTb.TextWrapping = 'NoWrap'; $lTb.TextTrimming = 'CharacterEllipsis'
        if ($useScroll) { $lTb.MaxWidth = ($colW - 6) }
        $lTb.HorizontalAlignment = 'Center'; $lTb.VerticalAlignment = 'Top'; $lTb.IsHitTestVisible = $false
        $lTb.Margin = [Windows.Thickness]::new(2, 6, 2, 0)
        [Windows.Controls.Grid]::SetRow($lTb, 1)
        [void]$cg.Children.Add($lTb)

        $colB.Child = $cg
        $colB.Add_MouseLeftButtonUp({
            param($s, $e)
            $c = $s.DataContext
            $c.Sel = [string]$s.Tag
            $script:StatsSel[$c.Id] = $c.Sel
            Update-CandleDetail $c
            $e.Handled = $true
        })
        [void]$rowSp.Children.Add($colB)
        $cols += [pscustomobject]@{ Key = [string]$it.Key; Bar = $candle; Label = $lTb; Val = $vTb; ActiveHex = [string]$it.Hex; DimHex = $dimHex }
    }

    $ctx.Cols = $cols
    [void]$plotWrap.Children.Add($rowSp)
    $sv.Content = $plotWrap
    [void]$chartGrid.Children.Add($sv)
    $outer.Child = $chartGrid
    [void]$StatsBody.Children.Add($outer)
    $detailHost = New-Object Windows.Controls.StackPanel
    $ctx.Host = $detailHost
    [void]$StatsBody.Children.Add($detailHost)
    Update-CandleDetail $ctx
}

function Get-AgyDir([string]$id) {
    if ($id -eq '__main__') { return (Join-Path $env:USERPROFILE '.gemini\antigravity') }
    $p = $script:Profiles | Where-Object { $_.Name -eq $id } | Select-Object -First 1
    if ($p) { return (Join-Path $p.Dir 'home\.gemini\antigravity') }
    return $null
}

function Get-StatsTargets([string]$id) {
    if ($id -like 'codex:*') {
        if ($id -eq 'codex:__all__') {
            $out = @()
            foreach ($ce in @($script:CodexRuntime)) {
                if ($ce.CodexHome -and (Test-Path $ce.CodexHome)) { $out += "$($ce.Id)=$($ce.CodexHome)" }
            }
            return $out
        }
        $envObj = $script:CodexRuntime | Where-Object { $_.Id -eq $id } | Select-Object -First 1
        if ($envObj -and $envObj.CodexHome -and (Test-Path $envObj.CodexHome)) { return @($envObj.CodexHome) }
        return @()
    }
    if ($id -eq '__all__') {
        $out = @()
        if (Test-ServiceEnabled 'gemini') {
            $ids = @(Resolve-OrderedIds $script:Order (@('__main__') + @($script:Profiles | ForEach-Object { $_.Name })))
            foreach ($aid in $ids) {
                $d = Get-AgyDir $aid
                if ($d -and (Test-Path $d)) { $out += "$aid=$d" }
            }
        }
        if (Test-ServiceEnabled 'codex') {
            $codexIds = @(Resolve-OrderedIds $script:CodexOrder @($script:CodexRuntime | ForEach-Object { $_.Id }))
            foreach ($cid in $codexIds) {
                $ce = $script:CodexRuntime | Where-Object { $_.Id -eq $cid } | Select-Object -First 1
                if ($ce -and $ce.CodexHome -and (Test-Path $ce.CodexHome)) { $out += "$($ce.Id)=$($ce.CodexHome)" }
            }
        }
        return $out
    }
    $dir = Get-AgyDir $id
    if ($dir -and (Test-Path $dir)) { return @($dir) }
    return @()
}

function Get-RefreshUi([string]$which) {
    if ($which -eq 'stats') {
        $isCdx = ($script:StatsProvider -eq 'codex') -or ($script:StatsProvider -eq 'mixed' -and [bool]$SvcCodex.IsChecked -and -not [bool]$SvcGemini.IsChecked)
        return @{
            Btn     = $StatsRefresh
            Ring    = $StatsRefreshRing
            Icon    = $StatsRefreshIcon
            Rot     = $StatsRefreshRot
            Scale   = $StatsRefreshScale
            Wrap    = $StatsProgressWrap
            Pill    = $StatsProgressPill
            Trans   = $StatsProgressTrans
            Body    = $StatsBody
            IdleTip = 'Пересчитать'
            BusyTip = 'Пересчёт статистики…'
            DimOp   = 0.58
            Accent  = $(if ($isCdx) { '#22BC88' } else { $script:Theme.Accent })
            RingBg  = $(if ($isCdx) { '#11372A' } else { $script:Theme.Tint })
        }
    }
    $isCdxMain = ($script:Provider -eq 'codex')
    return @{
        Btn     = $BtnRefresh
        Ring    = $BtnRefreshRing
        Icon    = $BtnRefreshIcon
        Rot     = $BtnRefreshRot
        Scale   = $BtnRefreshScale
        Wrap    = $MainProgressWrap
        Pill    = $MainProgressPill
        Trans   = $MainProgressTrans
        Body    = $List
        IdleTip = 'Обновить'
        BusyTip = 'Обновление…'
        DimOp   = 0.84
        Accent  = $(if ($isCdxMain) { '#22BC88' } else { $script:Theme.Accent })
        RingBg  = $(if ($isCdxMain) { '#11372A' } else { $script:Theme.Tint })
    }
}

function New-ShimmerBrush([string]$hex) {
    $c = [Windows.Media.ColorConverter]::ConvertFromString($hex)
    $transparent = [Windows.Media.Color]::FromArgb(0, $c.R, $c.G, $c.B)
    $bright = [Windows.Media.Color]::FromArgb(255, $c.R, $c.G, $c.B)
    $br = New-Object Windows.Media.LinearGradientBrush
    $br.StartPoint = [Windows.Point]::new(0, 0.5)
    $br.EndPoint = [Windows.Point]::new(1, 0.5)
    $br.GradientStops.Add((New-Object Windows.Media.GradientStop($transparent, 0.0)))
    $br.GradientStops.Add((New-Object Windows.Media.GradientStop($bright, 0.5)))
    $br.GradientStops.Add((New-Object Windows.Media.GradientStop($transparent, 1.0)))
    return $br
}

function Start-RefreshAnim([string]$which) {
    $st = $script:RefreshAnim[$which]
    if (-not $st) { return }
    $ui = Get-RefreshUi $which
    if (-not $ui.Icon) { return }

    $st.Phase = 'spinning'
    $st.StartedAt = Get-Date
    $st.DoneUntil = $null

    $ui.Btn.ToolTip = $ui.BusyTip
    $ui.Icon.Text = [string][char]0xE72C
    $ui.Icon.FontWeight = 'Normal'
    $ui.Icon.Foreground = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($ui.Accent))

    $ui.Scale.BeginAnimation([Windows.Media.ScaleTransform]::ScaleXProperty, $null)
    $ui.Scale.BeginAnimation([Windows.Media.ScaleTransform]::ScaleYProperty, $null)
    $ui.Scale.ScaleX = 1.0
    $ui.Scale.ScaleY = 1.0

    $ui.Ring.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($ui.RingBg))
    $ui.Ring.BorderBrush = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($ui.Accent))
    $ringIn = New-Object Windows.Media.Animation.DoubleAnimation(1.0, [TimeSpan]::FromMilliseconds(150))
    $ui.Ring.BeginAnimation([Windows.UIElement]::OpacityProperty, $ringIn)

    $spin = New-Object Windows.Media.Animation.DoubleAnimation(0.0, 360.0, [TimeSpan]::FromMilliseconds(720))
    $spin.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever
    $ui.Rot.BeginAnimation([Windows.Media.RotateTransform]::AngleProperty, $spin)

    $ui.Pill.Background = New-ShimmerBrush $ui.Accent
    $ui.Wrap.Visibility = 'Visible'
    $sweep = New-Object Windows.Media.Animation.DoubleAnimation(-160.0, 470.0, [TimeSpan]::FromMilliseconds(920))
    $sweep.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever
    $ease = New-Object Windows.Media.Animation.SineEase
    $ease.EasingMode = [Windows.Media.Animation.EasingMode]::EaseInOut
    $sweep.EasingFunction = $ease
    $ui.Trans.BeginAnimation([Windows.Media.TranslateTransform]::XProperty, $sweep)

    if ($ui.Body) {
        $dim = New-Object Windows.Media.Animation.DoubleAnimation([double]$ui.DimOp, [TimeSpan]::FromMilliseconds(160))
        $ui.Body.BeginAnimation([Windows.UIElement]::OpacityProperty, $dim)
    }
}

function Complete-RefreshAnim([string]$which, [bool]$isError = $false) {
    $st = $script:RefreshAnim[$which]
    if (-not $st) { return }
    $ui = Get-RefreshUi $which
    if (-not $ui.Icon) { return }

    $st.Phase = 'done'
    $st.DoneUntil = (Get-Date).AddMilliseconds(1050)

    $ui.Rot.BeginAnimation([Windows.Media.RotateTransform]::AngleProperty, $null)
    $ui.Rot.Angle = 0.0

    $ui.Trans.BeginAnimation([Windows.Media.TranslateTransform]::XProperty, $null)
    $ui.Wrap.Visibility = 'Collapsed'

    if ($ui.Body) {
        $undim = New-Object Windows.Media.Animation.DoubleAnimation(1.0, [TimeSpan]::FromMilliseconds(220))
        $easeOut = New-Object Windows.Media.Animation.CubicEase
        $easeOut.EasingMode = [Windows.Media.Animation.EasingMode]::EaseOut
        $undim.EasingFunction = $easeOut
        $ui.Body.BeginAnimation([Windows.UIElement]::OpacityProperty, $undim)
    }

    $fgHex = if ($isError) { '#E08161' } else { '#22BC88' }
    $bgHex = if ($isError) { '#3E2B24' } else { '#11372A' }
    $ui.Btn.ToolTip = if ($isError) { 'Ошибка обновления' } else { 'Обновлено' }
    $ui.Icon.Text = if ($isError) { [string][char]0xE783 } else { [string][char]0xE73E }
    $ui.Icon.FontWeight = 'Bold'
    $ui.Icon.Foreground = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($fgHex))
    $ui.Ring.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($bgHex))
    $ui.Ring.BorderBrush = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($fgHex))

    $pop = New-Object Windows.Media.Animation.DoubleAnimation(0.55, 1.0, [TimeSpan]::FromMilliseconds(280))
    $back = New-Object Windows.Media.Animation.BackEase
    $back.Amplitude = 0.55
    $back.EasingMode = [Windows.Media.Animation.EasingMode]::EaseOut
    $pop.EasingFunction = $back
    $ui.Scale.BeginAnimation([Windows.Media.ScaleTransform]::ScaleXProperty, $pop)
    $ui.Scale.BeginAnimation([Windows.Media.ScaleTransform]::ScaleYProperty, $pop)
}

function Reset-RefreshAnim([string]$which, [switch]$Immediate) {
    $st = $script:RefreshAnim[$which]
    if (-not $st) { return }
    $ui = Get-RefreshUi $which
    if (-not $ui.Icon) { return }

    $st.Phase = 'idle'
    $st.StartedAt = $null
    $st.DoneUntil = $null

    $ui.Rot.BeginAnimation([Windows.Media.RotateTransform]::AngleProperty, $null)
    $ui.Rot.Angle = 0.0
    $ui.Trans.BeginAnimation([Windows.Media.TranslateTransform]::XProperty, $null)
    $ui.Wrap.Visibility = 'Collapsed'

    if ($ui.Body) {
        $ui.Body.BeginAnimation([Windows.UIElement]::OpacityProperty, $null)
        $ui.Body.Opacity = 1.0
    }

    $ui.Btn.ToolTip = $ui.IdleTip
    $ui.Icon.Text = [string][char]0xE72C
    $ui.Icon.FontWeight = 'Normal'
    $ui.Icon.ClearValue([Windows.Controls.TextBlock]::ForegroundProperty)

    if ($Immediate) {
        $ui.Ring.BeginAnimation([Windows.UIElement]::OpacityProperty, $null)
        $ui.Ring.Opacity = 0.0
        $ui.Scale.BeginAnimation([Windows.Media.ScaleTransform]::ScaleXProperty, $null)
        $ui.Scale.BeginAnimation([Windows.Media.ScaleTransform]::ScaleYProperty, $null)
        $ui.Scale.ScaleX = 1.0
        $ui.Scale.ScaleY = 1.0
    } else {
        $fadeOut = New-Object Windows.Media.Animation.DoubleAnimation(0.0, [TimeSpan]::FromMilliseconds(200))
        $ui.Ring.BeginAnimation([Windows.UIElement]::OpacityProperty, $fadeOut)
        $softIn = New-Object Windows.Media.Animation.DoubleAnimation(0.82, 1.0, [TimeSpan]::FromMilliseconds(160))
        $ui.Scale.BeginAnimation([Windows.Media.ScaleTransform]::ScaleXProperty, $softIn)
        $ui.Scale.BeginAnimation([Windows.Media.ScaleTransform]::ScaleYProperty, $softIn)
    }
}

function Update-RefreshAnimations {
    $now = Get-Date
    $ms = $script:RefreshAnim['main']
    if ($ms.Phase -eq 'spinning') {
        $el = ($now - $ms.StartedAt).TotalMilliseconds
        $allIdle = (-not $script:StatusAsync) -and (-not $script:QuotaAsync) -and (-not $script:CodexQuotaAsync)
        if (($allIdle -and $el -ge 650) -or $el -ge 20000) {
            Complete-RefreshAnim 'main' $false
        }
    } elseif ($ms.Phase -eq 'done' -and $ms.DoneUntil -and $now -ge $ms.DoneUntil) {
        Reset-RefreshAnim 'main'
    }

    $ss = $script:RefreshAnim['stats']
    if ($ss.Phase -eq 'spinning') {
        $el = ($now - $ss.StartedAt).TotalMilliseconds
        if (((-not $script:StatsLoading) -and $el -ge 600) -or $el -ge 30000) {
            Complete-RefreshAnim 'stats' ([bool]$script:StatsError)
        }
    } elseif ($ss.Phase -eq 'done' -and $ss.DoneUntil -and $now -ge $ss.DoneUntil) {
        Reset-RefreshAnim 'stats'
    }
}

function Start-Stats([string]$id) {
    $targets = @(Get-StatsTargets $id)
    $script:StatsError = ''
    $script:StatsLoading = $false
    Start-RefreshAnim 'stats'
    if (-not $targets.Count) {
        $script:StatsData[$id] = [pscustomobject]@{ conversations = 0; rows = @(); acc_rows = @(); activity = @(); convs = @(); At = Get-Date }
    } elseif (-not (Test-Path $script:StatsPy)) {
        $script:StatsError = 'Рядом с загрузчиком нет stats.py.'
    } else {
        $flag = if ($id -eq '__all__') { '--mixed ' } elseif ($id -like 'codex:*') { '--codex ' } else { '' }
        $argStr = ($targets | ForEach-Object { '"' + ([string]$_).Replace('"', '') + '"' }) -join ' '
        $script:StatsLoading = (Start-BgCommand 'stats' $id ('"' + $script:Python + '" -I "' + $script:StatsPy + '" ' + $flag + $argStr))
    }
    Render-Stats
}

function Update-StatsHeaderSub {
    if ($script:StatsKey -ne '__all__') { return }
    $agyCount = 1 + $script:Profiles.Count
    $cdxCount = $script:CodexRuntime.Count
    $incG = (Test-ServiceEnabled 'gemini') -and [bool]$SvcGemini.IsChecked
    $incC = (Test-ServiceEnabled 'codex') -and [bool]$SvcCodex.IsChecked
    if ($incG -and $incC) {
        if ($cdxCount -gt 0) { $StatsSub.Text = "$agyCount Gemini · $cdxCount Codex · общая сводка" }
        else { $StatsSub.Text = "$agyCount $(Get-Plural $agyCount 'аккаунт' 'аккаунта' 'аккаунтов') · общая сводка" }
    } elseif ($incG) {
        $StatsSub.Text = "Только Gemini · $agyCount $(Get-Plural $agyCount 'аккаунт' 'аккаунта' 'аккаунтов')"
    } elseif ($incC) {
        $StatsSub.Text = "Только Codex (GPT) · $cdxCount $(Get-Plural $cdxCount 'окружение' 'окружения' 'окружений')"
    } else {
        $StatsSub.Text = 'Сервисы не выбраны'
    }
}

function Show-Stats([string]$id) {
    if ($script:StatsKey -ne $id) { $script:StatsSelectedDay = $null }
    $script:StatsKey = $id
    $script:StatsProvider = if ($id -eq '__all__') { 'mixed' } elseif ($id -like 'codex:*') { 'codex' } else { 'gemini' }
    if ($id -eq '__all__') {
        $gOn = Test-ServiceEnabled 'gemini'
        $cOn = Test-ServiceEnabled 'codex'
        $SvcGemini.Visibility = if ($gOn) { 'Visible' } else { 'Collapsed' }
        $SvcCodex.Visibility = if ($cOn) { 'Visible' } else { 'Collapsed' }
        if (-not $gOn) { $SvcGemini.IsChecked = $false } elseif (-not $cOn) { $SvcGemini.IsChecked = $true }
        if (-not $cOn) { $SvcCodex.IsChecked = $false } elseif (-not $gOn) { $SvcCodex.IsChecked = $true }
        $StatsServicesRow.Visibility = if ($gOn -and $cOn) { 'Visible' } else { 'Collapsed' }
    } else {
        $StatsServicesRow.Visibility = 'Collapsed'
    }
    if ($id -eq 'codex:__all__') {
        $count = $script:CodexRuntime.Count
        $StatsTitle.Text = 'Статистика · Codex (все)'
        $StatsSub.Text = "$count $(Get-Plural $count 'окружение' 'окружения' 'окружений') · общая сводка"
    } elseif ($id -like 'codex:*') {
        $ce = $script:CodexRuntime | Where-Object { $_.Id -eq $id } | Select-Object -First 1
        $title = if ($ce) { $ce.Title } else { $id.Substring(6) }
        $email = if ($ce) { $ce.Email } else { '' }
        $StatsTitle.Text = "Статистика · $title"
        $StatsSub.Text = if ($email) { $email } else { 'Локальные сессии Codex' }
    } elseif ($id -eq '__all__') {
        $StatsTitle.Text = 'Статистика · Все аккаунты'
        Update-StatsHeaderSub
    } else {
        $inf = $script:Info[$id]
        $email = if ($inf) { [string]$inf.Email } else { '' }
        if ($id -eq '__main__') { $title = Get-AccountTitle '__main__' }
        else {
            $title = $id
            $p = $script:Profiles | Where-Object { $_.Name -eq $id } | Select-Object -First 1
            if ($p -and $p.Email) { $email = $p.Email }
        }
        $StatsTitle.Text = "Статистика · $title"
        $StatsSub.Text = if ($email) { $email } else { 'Локальная история разговоров' }
    }
    $StatsOverlay.Visibility = 'Visible'
    $cached = $script:StatsData[$id]
    if (-not $cached -or ((Get-Date) - $cached.At).TotalSeconds -gt 30) { Start-Stats $id }
    else { Reset-RefreshAnim 'stats' -Immediate; Render-Stats }
}

function Get-TileXaml([string]$label, [string]$value, [string]$sub, [string]$tip = '') {
    $tipAttr = if ($tip) { " ToolTip=`"$((Esc $tip) -replace "`n", '&#10;')`"" } else { '' }
    @"
<Border Background="#181816" BorderBrush="#292927" BorderThickness="1" CornerRadius="10" Padding="12,10" Margin="0,0,8,8"$tipAttr>
  <StackPanel>
    <TextBlock Text="$(Esc $label)" FontSize="11.5" Foreground="#A2A19C"/>
    <TextBlock Text="$(Esc $value)" FontSize="20" FontWeight="SemiBold" Margin="0,2,0,0"/>
    <TextBlock Text="$(Esc $sub)" FontSize="11" Foreground="#7C7C74" Margin="0,1,0,0" TextTrimming="CharacterEllipsis"/>
  </StackPanel>
</Border>
"@
}

function Get-SectionXaml([string]$text) {
    "<TextBlock Text=`"$(Esc $text)`" FontSize=`"12`" Foreground=`"#A2A19C`" Margin=`"2,10,0,6`"/>"
}

function Get-StatsAccountLabel([string]$accId) {
    if ($accId -eq '__main__') {
        $mt = Get-AccountTitle '__main__'
        if ($mt -eq 'Основной') { return 'Основной · Gemini' }
        return "$mt · Основной"
    }
    if ($accId -like 'codex:*') {
        $ce = $script:CodexRuntime | Where-Object { $_.Id -eq $accId } | Select-Object -First 1
        $nm = if ($ce) { $ce.Title } else { $accId.Substring(6) }
        if ($script:StatsProvider -eq 'mixed') { return "$nm · Codex" }
        return $nm
    }
    return $accId
}

function Test-IsGptRow($r) {
    if (-not $r) { return $false }
    if ($r.PSObject.Properties['p'] -and [string]$r.p -eq 'codex') { return $true }
    $k = ("$(if ($r.PSObject.Properties['m']) { $r.m } else { '' }) $(if ($r.PSObject.Properties['name']) { $r.name } else { '' })").ToLowerInvariant()
    return ($k -match '\b(gpt|codex|o1|o3|o4)\b')
}

function Update-SelectedStatsDay {
    $ctx = $script:StatsDayContext
    if (-not $ctx) { return }
    $selKey = $script:StatsSelectedDay
    $selectedMeta = $null
    foreach ($k in $ctx.Cells.Keys) {
        $c = $ctx.Cells[$k]
        $isSel = ($selKey -and $k -eq $selKey)
        $c.SelBg.Visibility = if ($isSel) { 'Visible' } else { 'Collapsed' }
        if ($c.GemSeg) {
            $gHex = if ($isSel) { $script:Theme.Light } else { $script:Theme.Accent }
            $c.GemSeg.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($gHex))
        }
        if ($c.GptSeg) {
            $cHex = if ($isSel) { '#19C58D' } else { '#22BC88' }
            $c.GptSeg.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($cHex))
        }
        if ($c.SingleBar) {
            $colHex = if ($isSel) { $c.Meta.ActiveColor } else { $c.Meta.NormalColor }
            $c.SingleBar.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($colHex))
        }
        if ($isSel) { $selectedMeta = $c.Meta }
    }
    if (-not $selectedMeta) {
        $ctx.DetailBox.Visibility = 'Collapsed'
        return
    }
    $m = $selectedMeta
    $todayStr = (Get-Date).Date.ToString('yyyy-MM-dd')
    $dateText = $m.Date.ToString('d MMMM, dddd')
    if ($m.Key -eq $todayStr) { $dateText += ' · сегодня' }
    $ctx.DetailDate.Text = $dateText

    $tokInt = [int64][math]::Round($m.Tok)
    $ctx.DetailTokens.Text = "$(Format-ExactNum $m.Tok) $(Get-Plural $tokInt 'токен' 'токена' 'токенов')"

    if ($m.Busy) {
        $parts = @()
        if ($m.Tok -gt 0) {
            $parts += "вход $(Format-ExactNum $m.In)"
            if ($m.Cache -gt 0) { $parts += "кеш $(Format-ExactNum $m.Cache)" }
            $parts += "выход $(Format-ExactNum $m.Out)"
            if ($m.Think -gt 0) { $parts += "размышления $(Format-ExactNum $m.Think)" }
            $parts += "$(Format-ExactNum $m.Req) $(Get-Plural ([int64][math]::Round($m.Req)) 'запрос' 'запроса' 'запросов')"
        }
        if ($m.Min -gt 0) { $parts += (Format-Minutes $m.Min) }
        if ($m.Cost -ge 0.005) { $parts += "~$(Format-Usd $m.Cost)" }
        if (-not $parts.Count) { $parts += 'активность из каталога чатов' }
        $ctx.DetailSub.Text = $parts -join ' · '
        $extraLines = @()
        if ($m.Mixed -and (($m.GTok -gt 0 -or $m.GMin -gt 0) -and ($m.CTok -gt 0 -or $m.CMin -gt 0))) {
            $gPart = "Gemini: $(Format-Num $m.GTok)"
            if ($m.GMin -gt 0) { $gPart += " ($(Format-Minutes $m.GMin))" }
            $cPart = "GPT: $(Format-Num $m.CTok)"
            if ($m.CMin -gt 0) { $cPart += " ($(Format-Minutes $m.CMin))" }
            $extraLines += "$gPart · $cPart"
        }
        if ($m.Accs -and $m.Accs.Count -gt 1) {
            $extraLines += (($m.Accs | ForEach-Object { "$($_.Label): $(Format-ExactNum $_.Tok)" }) -join ' · ')
        }
        if ($extraLines.Count) {
            $ctx.DetailAccs.Text = $extraLines -join "`n"
            $ctx.DetailAccs.Visibility = 'Visible'
        } else {
            $ctx.DetailAccs.Visibility = 'Collapsed'
        }
    } else {
        $ctx.DetailSub.Text = 'В этот день активности не было'
        $ctx.DetailAccs.Visibility = 'Collapsed'
    }
    $ctx.DetailBox.Visibility = 'Visible'
}

function Render-Stats {
    $StatsBody.Children.Clear()
    $script:StatsModelCtx = $null
    $script:StatsDayContext = $null
    $data = $script:StatsData[$script:StatsKey]
    if (-not $data -or $script:StatsError) {
        $msg = if ($script:StatsError) { $script:StatsError } elseif ($script:StatsLoading) { 'Считаем статистику…' } else { 'Нет данных.' }
        Add-StatsXaml "<TextBlock Text=`"$(Esc $msg)`" Foreground=`"#A2A19C`" Margin=`"2,16,0,0`" TextWrapping=`"Wrap`"/>"
        return
    }

    $inv = [Globalization.CultureInfo]::InvariantCulture
    $today = (Get-Date).Date
    $from = switch ($script:StatsPeriod) { 'today' { $today } '7' { $today.AddDays(-6) } '30' { $today.AddDays(-29) } default { $null } }
    $fromStr = if ($from) { $from.ToString('yyyy-MM-dd') } else { '' }
    $isAllMode = ($script:StatsKey -eq '__all__' -or $script:StatsKey -eq 'codex:__all__')
    $isMixedMode = ($script:StatsProvider -eq 'mixed')
    $incGemini = if ($isMixedMode) { [bool]$SvcGemini.IsChecked } else { $script:StatsProvider -ne 'codex' }
    $incCodex  = if ($isMixedMode) { [bool]$SvcCodex.IsChecked }  else { $script:StatsProvider -eq 'codex' }
    if ($isMixedMode -and -not $incGemini -and -not $incCodex) {
        Add-StatsXaml "<TextBlock Text=`"Выберите хотя бы один сервис (Gemini или Codex).`" Foreground=`"#A2A19C`" Margin=`"2,16,0,0`" TextWrapping=`"Wrap`"/>"
        return
    }
    $showMixedVisual = $isMixedMode -and $incGemini -and $incCodex
    $showCodexAccent = ($script:StatsProvider -eq 'codex') -or ($isMixedMode -and $incCodex -and -not $incGemini)

    $rows = @($data.rows | Where-Object {
        if (-not $_ -or $_.d -lt $fromStr) { return $false }
        $isCdx = ($_.PSObject.Properties['p'] -and [string]$_.p -eq 'codex')
        if ($isCdx) { return $incCodex } else { return $incGemini }
    })
    $allActs = @(foreach ($a in @($data.activity | Where-Object { $_ })) {
        $gMin = if ($a.PSObject.Properties['g_min']) { [double]$a.g_min } else { if ($script:StatsProvider -eq 'codex') { 0.0 } else { [double]$a.min } }
        $cMin = if ($a.PSObject.Properties['c_min']) { [double]$a.c_min } else { if ($script:StatsProvider -eq 'codex') { [double]$a.min } else { 0.0 } }
        $gSt = if ($a.PSObject.Properties['g_steps']) { [int]$a.g_steps } else { if ($script:StatsProvider -eq 'codex') { 0 } else { [int]$a.steps } }
        $cSt = if ($a.PSObject.Properties['c_steps']) { [int]$a.c_steps } else { if ($script:StatsProvider -eq 'codex') { [int]$a.steps } else { 0 } }
        $useMin = if ($incGemini -and $incCodex) { [double]$a.min } elseif ($incCodex) { $cMin } else { $gMin }
        $useSt  = if ($incGemini -and $incCodex) { [int]$a.steps } elseif ($incCodex) { $cSt } else { $gSt }
        if ($useMin -gt 0 -or $useSt -gt 0) {
            [pscustomobject]@{
                d = [string]$a.d
                min = $useMin
                g_min = $(if ($incGemini) { $gMin } else { 0.0 })
                c_min = $(if ($incCodex) { $cMin } else { 0.0 })
                steps = $useSt
            }
        }
    })
    $acts = @($allActs | Where-Object { $_.d -ge $fromStr })
    $convSrc = if ($isMixedMode -and $incGemini -and -not $incCodex -and $data.PSObject.Properties['convs_g']) { $data.convs_g }
               elseif ($isMixedMode -and $incCodex -and -not $incGemini -and $data.PSObject.Properties['convs_c']) { $data.convs_c }
               else { $data.convs }
    $convCount = @($convSrc | Where-Object { @($_ | Where-Object { $_ -ge $fromStr }).Count -gt 0 }).Count

    # агрегаты по моделям, провайдерам и по дням
    $models = @{}
    $byDay = @{}
    $tot = @{ N = 0.0; In = 0.0; Out = 0.0; Think = 0.0; Cache = 0.0; Cw = 0.0; Gen = 0.0 }
    $provSum = @{ GTok = 0.0; CTok = 0.0; GCost = 0.0; CCost = 0.0; GN = 0.0; CN = 0.0 }
    foreach ($r in $rows) {
        $isGpt = Test-IsGptRow $r
        $mKey = "$(if ($isGpt) { 'gpt' } else { 'gem' })|$($r.m)"
        if (-not $models.ContainsKey($mKey)) {
            $models[$mKey] = [pscustomobject]@{ M = [string]$r.m; Name = [string]$r.name; IsGpt = $isGpt; N = 0.0; In = 0.0; Out = 0.0; Think = 0.0; Cache = 0.0; Cw = 0.0; Gen = 0.0; Ttft = 0.0; Cr = 0.0 }
        }
        $cw = if ($r.PSObject.Properties['cw']) { [double]$r.cw } else { 0.0 }
        $a = $models[$mKey]
        $a.N += $r.n; $a.In += $r.'in'; $a.Out += $r.out; $a.Think += $r.think; $a.Cache += $r.cache; $a.Cw += $cw
        $a.Gen += $r.gen; $a.Ttft += $r.ttft; $a.Cr += $r.cr
        if (-not $a.Name -and $r.name) { $a.Name = [string]$r.name }
        $tot.N += $r.n; $tot.In += $r.'in'; $tot.Out += $r.out; $tot.Think += $r.think; $tot.Cache += $r.cache; $tot.Cw += $cw; $tot.Gen += $r.gen
        if (-not $byDay.ContainsKey($r.d)) {
            $byDay[$r.d] = @{ N = 0.0; Tok = 0.0; In = 0.0; Cache = 0.0; Out = 0.0; Think = 0.0; Cost = 0.0; GTok = 0.0; CTok = 0.0 }
        }
        $rRate = Get-ModelPricing ([string]$r.m) ([string]$r.name)
        $rCost = (Get-TokenCost ([double]$r.'in') ([double]$r.cache) $cw ([double]$r.out) $rRate).Total
        $rTok = [double]$r.'in' + [double]$r.cache + [double]$r.out
        $bd = $byDay[$r.d]
        $bd.N += $r.n; $bd.In += $r.'in'; $bd.Cache += $r.cache; $bd.Out += $r.out; $bd.Think += $r.think
        $bd.Tok += $rTok
        $bd.Cost += $rCost
        if ($isGpt) {
            $bd.CTok += $rTok
            $provSum.CTok += $rTok; $provSum.CCost += $rCost; $provSum.CN += $r.n
        } else {
            $bd.GTok += $rTok
            $provSum.GTok += $rTok; $provSum.GCost += $rCost; $provSum.GN += $r.n
        }
    }
    $actMin = [double](($acts | Measure-Object -Property min -Sum).Sum)
    $actDays = @($acts | Where-Object { $_.steps -gt 0 }).Count
    $tokens = $tot.In + $tot.Cache + $tot.Out

    # группировка моделей по базовому имени (сумма по уровням мышления) + расчёт примерной стоимости по API
    $modelGroups = @{}
    $costTot = @{ Total = 0.0; In = 0.0; Cache = 0.0; Cw = 0.0; Out = 0.0; HasApprox = $false }
    foreach ($m in $models.Values) {
        $lbl = Get-ModelLabel $m.M $m.Name
        $rate = Get-ModelPricing $m.M $m.Name
        $mc = Get-TokenCost $m.In $m.Cache $m.Cw $m.Out $rate
        $costTot.Total += $mc.Total; $costTot.In += $mc.In; $costTot.Cache += $mc.Cache; $costTot.Cw += $mc.Cw; $costTot.Out += $mc.Out
        if ($rate.Approx) { $costTot.HasApprox = $true }

        $sp = Split-ModelGroup $lbl
        $gName = if ($sp.Group) { $sp.Group } else { $lbl }
        $lName = if ($sp.Level) { $sp.Level } else { 'Обычный' }
        if (-not $modelGroups.ContainsKey($gName)) {
            $modelGroups[$gName] = [pscustomobject]@{
                Group = $gName; IsGpt = $m.IsGpt; N = 0.0; In = 0.0; Out = 0.0; Think = 0.0; Cache = 0.0; Cw = 0.0; Gen = 0.0; Ttft = 0.0; Cr = 0.0; Cost = 0.0; Rate = $rate; Levels = @{}
            }
        }
        $g = $modelGroups[$gName]
        if ($m.IsGpt) { $g.IsGpt = $true }
        $g.N += $m.N; $g.In += $m.In; $g.Out += $m.Out; $g.Think += $m.Think; $g.Cache += $m.Cache; $g.Cw += $m.Cw
        $g.Gen += $m.Gen; $g.Ttft += $m.Ttft; $g.Cr += $m.Cr; $g.Cost += $mc.Total
        if (-not $g.Levels.ContainsKey($lName)) {
            $g.Levels[$lName] = [pscustomobject]@{
                Level = $lName; RawLevel = $sp.Level; N = 0.0; In = 0.0; Out = 0.0; Think = 0.0; Cache = 0.0; Cw = 0.0; Gen = 0.0; Ttft = 0.0; Cr = 0.0; Cost = 0.0
            }
        }
        $lv = $g.Levels[$lName]
        $lv.N += $m.N; $lv.In += $m.In; $lv.Out += $m.Out; $lv.Think += $m.Think; $lv.Cache += $m.Cache; $lv.Cw += $m.Cw
        $lv.Gen += $m.Gen; $lv.Ttft += $m.Ttft; $lv.Cr += $m.Cr; $lv.Cost += $mc.Total
    }

    # плитки с итогами
    $genSub = if ($tot.Gen -gt 0) { "генерация $(Format-Secs $tot.Gen)" } else { "$actDays $(Get-Plural $actDays 'день' 'дня' 'дней')" }
    $tokTipParts = @("Точно: $(Format-ExactNum $tokens) $(Get-Plural ([int64][math]::Round($tokens)) 'токен' 'токена' 'токенов')", "Вход: $(Format-ExactNum $tot.In)", "Кеш: $(Format-ExactNum $tot.Cache)", "Выход: $(Format-ExactNum $tot.Out)")
    if ($tot.Think -gt 0) { $tokTipParts += "Размышления: $(Format-ExactNum $tot.Think)" }
    $tiles = (Get-TileXaml 'Запросы' (Format-Num $tot.N) "$($modelGroups.Count) $(Get-Plural $modelGroups.Count 'модель' 'модели' 'моделей')") +
             (Get-TileXaml 'Токены' (Format-Num $tokens) "выход $(Format-Num $tot.Out) · кеш $(Format-Num $tot.Cache)" ($tokTipParts -join "`n")) +
             (Get-TileXaml 'Активность' (Format-Minutes $actMin) "$actDays $(Get-Plural $actDays 'день' 'дня' 'дней') с работой") +
             (Get-TileXaml 'Разговоры' ([string]$convCount) $genSub)
    Add-StatsXaml "<UniformGrid Columns=`"2`" Margin=`"0,4,-8,0`">$tiles</UniformGrid>"

    # примерная стоимость по API (стиль Cost Estimation из референса)
    $costVal = if ($costTot.Total -ge 0.005) { "~$(Format-Usd $costTot.Total)" } else { '$0.00' }
    $costTip = "Оценка стоимости всех токенов по публичным тарифам API (вход, выход, кеш) для каждой модели."
    if ($costTot.HasApprox) { $costTip += "`nДля части неизвестных моделей использован средний ориентировочный тариф." }
    $costRows = @(
        [pscustomobject]@{ Label = 'Вход';        Val = [double]$costTot.In;    TxtCol = '#BC8473'; BarCol = '#DD7A50'; Show = $true }
        [pscustomobject]@{ Label = 'Выход';       Val = [double]$costTot.Out;   TxtCol = '#22BC88'; BarCol = '#22BC88'; Show = $true }
        [pscustomobject]@{ Label = 'Чтение кеша'; Val = [double]$costTot.Cache; TxtCol = '#EABA34'; BarCol = '#AD800B'; Show = $true }
        [pscustomobject]@{ Label = 'Запись кеша'; Val = [double]$costTot.Cw;    TxtCol = '#8E59C5'; BarCol = '#8A58B1'; Show = ($costTot.Cw -ge 0.005) }
    )
    $costRowsXaml = ''
    $costBarCols = ''
    $costBarSegs = ''
    $costSumBar = [math]::Max(($costTot.In + $costTot.Out + $costTot.Cache + $costTot.Cw), 0.0)
    $segIdx = 0
    foreach ($cr in $costRows) {
        if (-not $cr.Show) { continue }
        $costRowsXaml += @"
<Grid Margin="0,2,0,0">
  <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
  <TextBlock Text="$(Esc $cr.Label)" FontSize="11.5" Foreground="#A2A19C"/>
  <TextBlock Grid.Column="1" Text="$(Esc (Format-Usd $cr.Val))" FontSize="11.5" FontWeight="SemiBold" Foreground="$($cr.TxtCol)"/>
</Grid>
"@
        if ($costSumBar -gt 0 -and $cr.Val -gt 0) {
            $wStar = [math]::Max($cr.Val / $costSumBar, 0.008)
            $costBarCols += "<ColumnDefinition Width=`"$($wStar.ToString('0.####', $inv))*`"/>"
            $costBarSegs += "<Border Grid.Column=`"$segIdx`" Background=`"$($cr.BarCol)`"/>"
            $segIdx++
        }
    }
    $costBarXaml = if ($segIdx -gt 0) {
        "<Border CornerRadius=`"3`" Height=`"6`" ClipToBounds=`"True`" Background=`"#2A2927`" Margin=`"0,8,0,0`"><Grid><Grid.ColumnDefinitions>$costBarCols</Grid.ColumnDefinitions>$costBarSegs</Grid></Border>"
    } else {
        "<Border CornerRadius=`"3`" Height=`"6`" Background=`"#2A2927`" Margin=`"0,8,0,0`"/>"
    }
    Add-StatsXaml @"
<Border Background="#181816" BorderBrush="#292927" BorderThickness="1" CornerRadius="10" Padding="13,11" Margin="0,0,0,8" ToolTip="$(Esc $costTip)">
  <StackPanel>
    <Grid Margin="0,0,0,7">
      <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
      <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
        <TextBlock Text="Примерно по API" FontSize="12.5" FontWeight="SemiBold" Foreground="#D7D4CD" VerticalAlignment="Center"/>
        <Border CornerRadius="5" Background="#2A2925" Padding="6,1.5" Margin="8,0,0,0" VerticalAlignment="Center">
          <TextBlock Text="эквивалент API" FontSize="10" Foreground="#A2A19C"/>
        </Border>
      </StackPanel>
      <TextBlock Grid.Column="1" Text="$(Esc $costVal)" FontSize="17" FontWeight="SemiBold" Foreground="#FFFFFF" VerticalAlignment="Center"/>
    </Grid>
    $costRowsXaml
    $costBarXaml
  </StackPanel>
</Border>
"@

    # доля Gemini vs GPT в общей статистике
    if ($showMixedVisual -and $provSum.GTok -gt 0 -and $provSum.CTok -gt 0) {
        $pTot = $provSum.GTok + $provSum.CTok
        $gShare = $provSum.GTok / $pTot
        $cShare = $provSum.CTok / $pTot
        $gPct = [int][math]::Round($gShare * 100)
        $cPct = 100 - $gPct
        $gBarW = [math]::Max($gShare, 0.02)
        $cBarW = [math]::Max($cShare, 0.02)
        $gTxt = "Gemini · $gPct% ($(Format-Num $provSum.GTok) · ~$(Format-Usd $provSum.GCost))"
        $cTxt = "GPT · $cPct% ($(Format-Num $provSum.CTok) · ~$(Format-Usd $provSum.CCost))"
        Add-StatsXaml @"
<Border Background="#181816" BorderBrush="#292927" BorderThickness="1" CornerRadius="10" Padding="12,9" Margin="0,0,0,8">
  <StackPanel>
    <Grid Margin="0,0,0,7">
      <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
      <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
        <Ellipse Width="7" Height="7" Fill="$($script:Theme.Accent)" Margin="0,0,6,0" VerticalAlignment="Center"/>
        <TextBlock Text="$(Esc $gTxt)" FontSize="11.5" Foreground="#D7D4CD" TextTrimming="CharacterEllipsis"/>
      </StackPanel>
      <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center" Margin="8,0,0,0">
        <Ellipse Width="7" Height="7" Fill="#22BC88" Margin="0,0,6,0" VerticalAlignment="Center"/>
        <TextBlock Text="$(Esc $cTxt)" FontSize="11.5" Foreground="#22BC88"/>
      </StackPanel>
    </Grid>
    <Border CornerRadius="3" Height="6" ClipToBounds="True" Background="#2A2927">
      <Grid>
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="$($gBarW.ToString('0.###', $inv))*"/>
          <ColumnDefinition Width="$($cBarW.ToString('0.###', $inv))*"/>
        </Grid.ColumnDefinitions>
        <Border Grid.Column="0" Background="$($script:Theme.Accent)"/>
        <Border Grid.Column="1" Background="#22BC88"/>
      </Grid>
    </Border>
  </StackPanel>
</Border>
"@
    }

    # активность по дням
    if ($script:StatsPeriod -ne 'today') {
        $actByDay = @{}
        foreach ($a in @($allActs)) { if ($a) { $actByDay[[string]$a.d] = $a } }
        $accByDay = @{}
        if ($isAllMode -and $data.PSObject.Properties['acc_rows']) {
            foreach ($ar in @($data.acc_rows | Where-Object {
                if (-not $_ -or $_.d -lt $fromStr) { return $false }
                $isCdx = ([string]$_.a -like 'codex:*')
                if ($isCdx) { return $incCodex } else { return $incGemini }
            })) {
                $dk = [string]$ar.d
                $ak = [string]$ar.a
                if (-not $accByDay.ContainsKey($dk)) { $accByDay[$dk] = @{} }
                if (-not $accByDay[$dk].ContainsKey($ak)) { $accByDay[$dk][$ak] = 0.0 }
                $accByDay[$dk][$ak] += [double]$ar.'in' + [double]$ar.cache + [double]$ar.out
            }
        }
        $useHeat = ($script:StatsPeriod -ne '7')
        $calMode = $false
        $days = switch ($script:StatsPeriod) {
            'today' { 1 } '7' { 7 } '30' { 30 }
            default {
                $firstAct = @($allActs | Where-Object { $_ })
                $first = if ($firstAct.Count) { [datetime]::ParseExact([string]$firstAct[0].d, 'yyyy-MM-dd', $inv) } else { $today }
                $startMon = $first.AddDays(-(([int]$first.DayOfWeek + 6) % 7))
                [int](($today - $startMon).TotalDays + 1)
            }
        }
        $maxMin = 0.0; $maxTokD = 0.0
        for ($i = $days - 1; $i -ge 0; $i--) {
            $k = $today.AddDays(-$i).ToString('yyyy-MM-dd')
            if ($actByDay[$k] -and [double]$actByDay[$k].min -gt $maxMin) { $maxMin = [double]$actByDay[$k].min }
            if ($byDay[$k] -and [double]$byDay[$k].Tok -gt $maxTokD) { $maxTokD = [double]$byDay[$k].Tok }
        }

        if ($useHeat) {
            if (-not $script:StatsHeatMetric) { $script:StatsHeatMetric = 'tok' }
            $hm = [string]$script:StatsHeatMetric
            $metricOf = {
                param($k)
                $ao = $actByDay[$k]; $ds = $byDay[$k]
                $r = switch ($hm) {
                    'req'  { if ($ds) { [double]$ds.N } else { 0.0 } }
                    'min'  { if ($ao) { [double]$ao.min } else { 0.0 } }
                    'cost' { if ($ds) { [double]$ds.Cost } else { 0.0 } }
                    default { if ($ds) { [double]$ds.Tok } else { 0.0 } }
                }
                [double]$r
            }
            $lerpHex = {
                param($a, $b, $t)
                $ca = [Windows.Media.ColorConverter]::ConvertFromString($a)
                $cb = [Windows.Media.ColorConverter]::ConvertFromString($b)
                $rr = [int]([double]$ca.R + ([double]$cb.R - [double]$ca.R) * $t)
                $gg = [int]([double]$ca.G + ([double]$cb.G - [double]$ca.G) * $t)
                $bb = [int]([double]$ca.B + ([double]$cb.B - [double]$ca.B) * $t)
                '#{0:X2}{1:X2}{2:X2}' -f $rr, $gg, $bb
            }
            $spanStart = $today.AddDays(-($days - 1))
            $startMon = $spanStart.AddDays(-(([int]$spanStart.DayOfWeek + 6) % 7))
            $nz = @(@(for ($i = $days - 1; $i -ge 0; $i--) {
                $v = [double](& $metricOf ($today.AddDays(-$i).ToString('yyyy-MM-dd')))
                if ($v -gt 0) { $v }
            }) | Sort-Object)
            $q = @(0.0, 0.0, 0.0)
            if ($nz.Count) { $q = @(0.25, 0.5, 0.75 | ForEach-Object { [double]$nz[[int][math]::Floor($_ * ($nz.Count - 1))] }) }
            # record day per metric is stored on disk so it survives log cleanup
            $recFile = Join-Path $env:LOCALAPPDATA 'MultiGravity\records.json'
            $recKey = "$($script:StatsKey)|$([int]$incGemini)$([int]$incCodex)|$hm"
            $recs = @{}
            if (-not $Snapshot) {
                try {
                    if (Test-Path $recFile) {
                        $recObj = Get-Content $recFile -Raw -Encoding UTF8 | ConvertFrom-Json
                        foreach ($rp in $recObj.PSObject.Properties) { $recs[$rp.Name] = $rp.Value }
                    }
                } catch { }
            }
            $bestK = $null; $bestV = 0.0
            for ($i = $days - 1; $i -ge 0; $i--) {
                $bk = $today.AddDays(-$i).ToString('yyyy-MM-dd')
                $bv = [double](& $metricOf $bk)
                if ($bv -gt $bestV) { $bestV = $bv; $bestK = $bk }
            }
            $rec = $recs[$recKey]
            if ($bestK -and (-not $rec -or $bestV -gt [double]$rec.v)) {
                $rec = [pscustomobject]@{ d = $bestK; v = $bestV }
                $recs[$recKey] = $rec
                if (-not $Snapshot) {
                    try {
                        $null = New-Item -ItemType Directory -Force -Path (Split-Path $recFile)
                        [IO.File]::WriteAllText($recFile, ($recs | ConvertTo-Json -Depth 4), (New-Object Text.UTF8Encoding($false)))
                    } catch { }
                }
            }
            $recDay = ''; $recVal = 0.0
            if ($rec) {
                $rd = $rec.d
                $recDay = if ($rd -is [datetime]) { $rd.ToString('yyyy-MM-dd') } else { [string]$rd }
                $recVal = [double]$rec.v
            }
            $recValText = switch ($hm) {
                'req'  { "$(Format-ExactNum $recVal) $(Get-Plural ([int64][math]::Round($recVal)) 'запрос' 'запроса' 'запросов')" }
                'min'  { Format-Minutes $recVal }
                'cost' { "~$(Format-Usd $recVal)" }
                default { "$(Format-ExactNum $recVal) $(Get-Plural ([int64][math]::Round($recVal)) 'токен' 'токена' 'токенов')" }
            }
            $recText = ''
            if ($recDay) {
                try {
                    $recDt = [datetime]::ParseExact($recDay, 'yyyy-MM-dd', $inv)
                    $recText = "★ Рекорд дня · $($recDt.ToString('d MMMM yyyy')) · $recValText"
                    if ($recDay -eq $today.ToString('yyyy-MM-dd')) { $recText += ' · сегодня' }
                } catch { $recDay = '' }
            }
            $weeks = [int][math]::Ceiling((($today - $startMon).TotalDays + 1) / 7.0)
            $cs = [int][math]::Min(22, [math]::Max(11, [math]::Floor(520 / [math]::Max($weeks, 1)) - 3))
            $lastMonth = -1
            $lvlT = @(0.28, 0.5, 0.75, 1.0)
        }
        $firstLabel = $today.AddDays(-($days - 1)).ToString('d MMM')
        $accentColor = if ($showCodexAccent) { '#22BC88' } else { $script:Theme.Accent }
        $activeBarHex = if ($showCodexAccent) { '#19C58D' } else { $script:Theme.Light }
        $selBgHex = if ($showCodexAccent) { '#11372A' } else { $script:Theme.Tint }
        $legendXaml = if ($showMixedVisual) {
            "<StackPanel Orientation=`"Horizontal`" VerticalAlignment=`"Center`" Margin=`"10,0,0,0`"><Ellipse Width=`"6`" Height=`"6`" Fill=`"$($script:Theme.Accent)`" Margin=`"0,0,4,0`" VerticalAlignment=`"Center`"/><TextBlock Text=`"Gemini`" FontSize=`"10.5`" Foreground=`"#A2A19C`" Margin=`"0,0,8,0`"/><Ellipse Width=`"6`" Height=`"6`" Fill=`"#22BC88`" Margin=`"0,0,4,0`" VerticalAlignment=`"Center`"/><TextBlock Text=`"GPT`" FontSize=`"10.5`" Foreground=`"#A2A19C`"/></StackPanel>"
        } else { '' }

        $rightHeaderXaml = '<TextBlock Grid.Column="1" Text="нажмите на день" FontSize="11" Foreground="#5A5955" VerticalAlignment="Center"/>'
        $gridXaml = "<Border BorderBrush=`"#3F3F3F`" BorderThickness=`"0,0,0,1`"><UniformGrid x:Name=`"ActGrid`" Rows=`"1`" Columns=`"$days`" Height=`"66`"/></Border>"
        $footerXaml = @"
<Grid Margin="2,6,2,0">
  <TextBlock Text="$(Esc $firstLabel)" FontSize="11" Foreground="#7C7C74"/>
  <TextBlock Text="сегодня" FontSize="11" Foreground="#7C7C74" HorizontalAlignment="Right"/>
</Grid>
"@
        if ($useHeat) {
            $rightHeaderXaml = '<StackPanel x:Name="MetricChips" Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center"/>'
            $gridXaml = '<ScrollViewer x:Name="HeatScroll" HorizontalScrollBarVisibility="Auto" VerticalScrollBarVisibility="Disabled" Focusable="False"><Grid x:Name="ActGrid" HorizontalAlignment="Left"/></ScrollViewer>'
            $footerXaml = @"
<Grid Margin="2,6,2,0">
  <TextBlock Text="$(Esc $firstLabel)" FontSize="11" Foreground="#7C7C74" VerticalAlignment="Center"/>
  <StackPanel x:Name="HeatLegend" Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center"/>
</Grid>
"@
        }

        if ($useHeat) {
            $footerXaml = "<StackPanel>$footerXaml<TextBlock x:Name=`"RecordText`" FontSize=`"11.5`" Foreground=`"#EABA34`" Margin=`"2,6,0,0`"/></StackPanel>"
        }
        $daySection = [Windows.Markup.XamlReader]::Parse(@"
<StackPanel xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
            xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml">
  <Grid Margin="2,10,2,6">
    <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
    <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
      <TextBlock Text="Активность по дням" FontSize="12" Foreground="#A2A19C" VerticalAlignment="Center"/>
      $legendXaml
    </StackPanel>
    $rightHeaderXaml
  </Grid>
  <Border Background="#181816" BorderBrush="#292927" BorderThickness="1" CornerRadius="10" Padding="10,10,10,8">
    <StackPanel>
      $gridXaml
      $footerXaml
      <Border x:Name="DayDetailBox" BorderBrush="#292927" BorderThickness="0,1,0,0" Margin="0,8,0,0" Padding="0,8,0,0" Visibility="Collapsed">
        <StackPanel>
          <Grid>
            <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <TextBlock x:Name="DayDetailDate" FontSize="12" FontWeight="SemiBold" Foreground="#D7D4CD" TextTrimming="CharacterEllipsis"/>
            <TextBlock x:Name="DayDetailTokens" Grid.Column="1" FontSize="12.5" FontWeight="SemiBold" Foreground="$accentColor" Margin="8,0,0,0"/>
          </Grid>
          <TextBlock x:Name="DayDetailSub" FontSize="11" Foreground="#A2A19C" Margin="0,3,0,0" TextWrapping="Wrap"/>
          <TextBlock x:Name="DayDetailAccs" FontSize="11" Foreground="#7C7C74" Margin="0,3,0,0" TextWrapping="Wrap" Visibility="Collapsed"/>
        </StackPanel>
      </Border>
    </StackPanel>
  </Border>
</StackPanel>
"@)

        $actGrid = $daySection.FindName('ActGrid')
        if ($calMode) {
            $actGrid.HorizontalAlignment = 'Stretch'
            for ($w = 0; $w -lt 7; $w++) {
                $cdw = New-Object Windows.Controls.ColumnDefinition
                $cdw.Width = New-Object Windows.GridLength (1, [Windows.GridUnitType]::Star)
                [void]$actGrid.ColumnDefinitions.Add($cdw)
            }
            $rd0 = New-Object Windows.Controls.RowDefinition
            $rd0.Height = New-Object Windows.GridLength 18
            [void]$actGrid.RowDefinitions.Add($rd0)
            for ($w = 0; $w -lt $weeks; $w++) {
                $rdw = New-Object Windows.Controls.RowDefinition
                $rdw.Height = New-Object Windows.GridLength 38
                [void]$actGrid.RowDefinitions.Add($rdw)
            }
            $dowAll = @('Пн', 'Вт', 'Ср', 'Чт', 'Пт', 'Сб', 'Вс')
            for ($w = 0; $w -lt 7; $w++) {
                $dl = New-Object Windows.Controls.TextBlock
                $dl.Text = $dowAll[$w]; $dl.FontSize = 10.5; $dl.Foreground = (New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#7C7C74')))
                $dl.HorizontalAlignment = 'Center'; $dl.VerticalAlignment = 'Center'
                [Windows.Controls.Grid]::SetRow($dl, 0)
                [Windows.Controls.Grid]::SetColumn($dl, $w)
                [void]$actGrid.Children.Add($dl)
            }
        } elseif ($useHeat) {
            $cd0 = New-Object Windows.Controls.ColumnDefinition
            $cd0.Width = [Windows.GridLength]::Auto
            [void]$actGrid.ColumnDefinitions.Add($cd0)
            for ($w = 0; $w -lt $weeks; $w++) {
                $cdw = New-Object Windows.Controls.ColumnDefinition
                $cdw.Width = New-Object Windows.GridLength ($cs + 3)
                [void]$actGrid.ColumnDefinitions.Add($cdw)
            }
            $rd0 = New-Object Windows.Controls.RowDefinition
            $rd0.Height = New-Object Windows.GridLength 14
            [void]$actGrid.RowDefinitions.Add($rd0)
            for ($w = 0; $w -lt 7; $w++) {
                $rdw = New-Object Windows.Controls.RowDefinition
                $rdw.Height = New-Object Windows.GridLength ($cs + 3)
                [void]$actGrid.RowDefinitions.Add($rdw)
            }
            $dowNames = @{ 0 = 'Пн'; 2 = 'Ср'; 4 = 'Пт' }
            foreach ($dk2 in $dowNames.Keys) {
                $dl = New-Object Windows.Controls.TextBlock
                $dl.Text = $dowNames[$dk2]; $dl.FontSize = 10; $dl.Foreground = (New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#7C7C74')))
                $dl.VerticalAlignment = 'Center'; $dl.Margin = [Windows.Thickness]::new(0, 0, 5, 0)
                [Windows.Controls.Grid]::SetRow($dl, $dk2 + 1)
                [void]$actGrid.Children.Add($dl)
            }
        }
        $dayCellStyle = $Window.FindResource('DayBarCell')
        $selBgBrush = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($selBgHex))
        $dayCells = @{}

        for ($i = $days - 1; $i -ge 0; $i--) {
            $day = $today.AddDays(-$i); $k = $day.ToString('yyyy-MM-dd')
            $actObj = $actByDay[$k]
            $min = if ($actObj) { [double]$actObj.min } else { 0.0 }
            $gMin = if ($actObj -and $actObj.PSObject.Properties['g_min']) { [double]$actObj.g_min } else { 0.0 }
            $cMin = if ($actObj -and $actObj.PSObject.Properties['c_min']) { [double]$actObj.c_min } else { 0.0 }
            $dStat = $byDay[$k]
            $req = if ($dStat) { $dStat.N } else { 0.0 }
            $tok = if ($dStat) { $dStat.Tok } else { 0.0 }
            $gTok = if ($dStat) { $dStat.GTok } else { 0.0 }
            $cTok = if ($dStat) { $dStat.CTok } else { 0.0 }
            $inTok = if ($dStat) { $dStat.In } else { 0.0 }
            $cacheTok = if ($dStat) { $dStat.Cache } else { 0.0 }
            $outTok = if ($dStat) { $dStat.Out } else { 0.0 }
            $thinkTok = if ($dStat) { $dStat.Think } else { 0.0 }
            $dayCost = if ($dStat) { $dStat.Cost } else { 0.0 }
            $busy = $min -gt 0 -or $req -gt 0 -or $tok -gt 0

            $h = if ($busy -and $maxTokD -gt 0) { [math]::Max(4, 56 * $tok / $maxTokD) } elseif ($busy -and $maxMin -gt 0) { [math]::Max(4, 56 * $min / $maxMin) } elseif ($busy) { 4 } else { 2 }
            $color = if ($busy) { $accentColor } else { '#2A2927' }
            if ($useHeat) {
                $mv = [double](& $metricOf $k)
                $lvl = if ($mv -le 0) { 0 } else { 1 + [int]($mv -gt $q[0]) + [int]($mv -gt $q[1]) + [int]($mv -gt $q[2]) }
                $isC = if (($gMin + $cMin) -gt 0) { $cMin -gt $gMin } else { $cTok -gt $gTok }
                $dayAccent = if ($showMixedVisual -and $isC) { '#22BC88' } else { $accentColor }
                $color = if ($lvl -eq 0) { '#2A2927' } else { & $lerpHex '#2A2927' $dayAccent ($lvlT[$lvl - 1]) }
            }
            $selBarColor = if ($busy) { $activeBarHex } else { '#5A5955' }
            if ($useHeat -and $recDay -and $k -eq $recDay) { $color = '#EABA34'; $selBarColor = '#EABA34' }
            $tip = if ($busy) {
                $tLines = @("$($day.ToString('d MMMM, dddd'))", "Активность: $(Format-Minutes $min)")
                if ($showMixedVisual -and (($gMin -gt 0 -or $gTok -gt 0) -and ($cMin -gt 0 -or $cTok -gt 0))) {
                    $tLines += "Gemini: $(Format-Minutes $gMin) · GPT: $(Format-Minutes $cMin)"
                } elseif ($showMixedVisual -and ($cMin -gt 0 -or $cTok -gt 0)) {
                    $tLines += "GPT / Codex"
                }
                if ($tok -gt 0) { $tLines += "Запросы: $(Format-ExactNum $req) · токены: $(Format-ExactNum $tok)" }
                $tLines += 'Нажмите для подробностей'
                $tLines -join "`n"
            } else {
                "$($day.ToString('d MMMM, dddd'))`nБез работы · 0 токенов"
            }

            if ($useHeat -and $recDay -and $k -eq $recDay) { $tip = "★ Рекорд дня`n$tip" }
            $dayAccs = @()
            if ($isAllMode -and $accByDay.ContainsKey($k)) {
                $dayAccs = @($accByDay[$k].GetEnumerator() | Where-Object { $_.Value -gt 0 } | Sort-Object Value -Descending | ForEach-Object {
                    [pscustomobject]@{ Label = (Get-StatsAccountLabel ([string]$_.Key)); Tok = [double]$_.Value }
                })
            }

            $cell = New-Object Windows.Controls.Border
            $cell.Style = $dayCellStyle
            $cell.Tag = $k
            $cell.ToolTip = $tip
            $cellGrid = New-Object Windows.Controls.Grid
            $selBg = New-Object Windows.Controls.Border
            $selBg.CornerRadius = [Windows.CornerRadius]::new(4)
            $selBg.Background = $selBgBrush
            $selBg.Visibility = 'Collapsed'

            $gemSeg = $null
            $gptSeg = $null
            $singleBar = $null
            $bar = New-Object Windows.Controls.Border
            $bar.VerticalAlignment = 'Bottom'
            $bar.Height = $h
            $bar.CornerRadius = [Windows.CornerRadius]::new(3, 3, 0, 0)
            $bar.Width = 18
            $bar.Margin = [Windows.Thickness]::new(0)
            if ($useHeat) {
                $bar.VerticalAlignment = 'Center'; $bar.HorizontalAlignment = 'Center'
                $bar.Width = $cs; $bar.Height = $cs
                $bar.CornerRadius = [Windows.CornerRadius]::new(3)
                $bar.Margin = [Windows.Thickness]::new(0)
                if ($calMode) {
                    $bar.Width = [double]::NaN; $bar.Height = [double]::NaN
                    $bar.HorizontalAlignment = 'Stretch'; $bar.VerticalAlignment = 'Stretch'
                    $bar.CornerRadius = [Windows.CornerRadius]::new(6)
                    $bar.Margin = [Windows.Thickness]::new(2)
                }
                $selBg.BorderBrush = (New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#FFFFFF')))
                $selBg.BorderThickness = [Windows.Thickness]::new(1.5)
                $selBg.Background = [Windows.Media.Brushes]::Transparent
            }

            if ($showMixedVisual -and $busy -and -not $useHeat) {
                $gw = if (($gMin + $cMin) -gt 0) { $gMin } else { $gTok }
                $cw = if (($gMin + $cMin) -gt 0) { $cMin } else { $cTok }
                if ($gw -gt 0 -and $cw -gt 0) {
                    $bar.ClipToBounds = $true
                    $gFrac = $gw / ($gw + $cw)
                    $cFrac = $cw / ($gw + $cw)
                    $gStar = [math]::Max($gFrac, 0.12)
                    $cStar = [math]::Max($cFrac, 0.12)
                    $stackGrid = New-Object Windows.Controls.Grid
                    $rd1 = New-Object Windows.Controls.RowDefinition
                    $rd1.Height = New-Object Windows.GridLength($gStar, [Windows.GridUnitType]::Star)
                    $rd2 = New-Object Windows.Controls.RowDefinition
                    $rd2.Height = New-Object Windows.GridLength($cStar, [Windows.GridUnitType]::Star)
                    [void]$stackGrid.RowDefinitions.Add($rd1)
                    [void]$stackGrid.RowDefinitions.Add($rd2)
                    $gemSeg = New-Object Windows.Controls.Border
                    $gemSeg.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($script:Theme.Accent))
                    [Windows.Controls.Grid]::SetRow($gemSeg, 0)
                    $gptSeg = New-Object Windows.Controls.Border
                    $gptSeg.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#22BC88'))
                    [Windows.Controls.Grid]::SetRow($gptSeg, 1)
                    [void]$stackGrid.Children.Add($gemSeg)
                    [void]$stackGrid.Children.Add($gptSeg)
                    $bar.Child = $stackGrid
                } elseif ($cw -gt 0) {
                    $gptSeg = $bar
                    $bar.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#22BC88'))
                } else {
                    $gemSeg = $bar
                    $bar.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($script:Theme.Accent))
                }
            } else {
                $singleBar = $bar
                $bar.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($color))
            }

            [void]$cellGrid.Children.Add($selBg)
            [void]$cellGrid.Children.Add($bar)
            if ($calMode) {
                $dn = New-Object Windows.Controls.TextBlock
                $dn.Text = if ($day.Day -eq 1) { $day.ToString('d MMM') } else { [string]$day.Day }
                $dn.FontSize = 11.5; $dn.IsHitTestVisible = $false
                $dn.HorizontalAlignment = 'Center'; $dn.VerticalAlignment = 'Center'
                $dn.Foreground = if ($lvl -ge 3) { [Windows.Media.Brushes]::Black } else { [Windows.Media.Brushes]::Silver }
                [void]$cellGrid.Children.Add($dn)
            }
            $cell.Child = $cellGrid
            $cell.Add_MouseLeftButtonUp({
                param($s, $e)
                $dk = [string]$s.Tag
                if ($script:StatsSelectedDay -eq $dk) { $script:StatsSelectedDay = $null }
                else { $script:StatsSelectedDay = $dk }
                Update-SelectedStatsDay
                $e.Handled = $true
            })
            if ($useHeat) {
                $dow = ([int]$day.DayOfWeek + 6) % 7
                $col = [int][math]::Floor(($day - $startMon).TotalDays / 7)
                if ($calMode) {
                    [Windows.Controls.Grid]::SetRow($cell, $col + 1)
                    [Windows.Controls.Grid]::SetColumn($cell, $dow)
                } else {
                    [Windows.Controls.Grid]::SetRow($cell, $dow + 1)
                    [Windows.Controls.Grid]::SetColumn($cell, $col + 1)
                }
                if (-not $calMode -and ($dow -eq 0 -or $lastMonth -eq -1) -and $day.Month -ne $lastMonth) {
                    $lastMonth = $day.Month
                    if ($col -gt 0 -or $day.AddDays(14).Month -eq $day.Month) {
                        $ml = New-Object Windows.Controls.TextBlock
                        $ml.Text = $day.ToString('MMM'); $ml.FontSize = 10; $ml.Foreground = (New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#7C7C74')))
                        [Windows.Controls.Grid]::SetRow($ml, 0)
                        [Windows.Controls.Grid]::SetColumn($ml, $col + 1)
                        [Windows.Controls.Grid]::SetColumnSpan($ml, 3)
                        [void]$actGrid.Children.Add($ml)
                    }
                }
            }
            [void]$actGrid.Children.Add($cell)

            $dayCells[$k] = [pscustomobject]@{
                SelBg     = $selBg
                GemSeg    = $gemSeg
                GptSeg    = $gptSeg
                SingleBar = $singleBar
                Meta      = [pscustomobject]@{
                    Key = $k; Date = $day; Min = $min; GMin = $gMin; CMin = $cMin; Req = $req; Tok = $tok; GTok = $gTok; CTok = $cTok
                    In = $inTok; Cache = $cacheTok; Out = $outTok; Think = $thinkTok; Cost = $dayCost
                    Busy = $busy; Mixed = $showMixedVisual; NormalColor = $color; ActiveColor = $selBarColor; Accs = $dayAccs
                }
            }
        }

        if ($useHeat) {
            $chipHost = $daySection.FindName('MetricChips')
            foreach ($mc in @(@('tok', 'Токены'), @('req', 'Запросы'), @('min', 'Время'), @('cost', '$ API'))) {
                $isSelChip = ($mc[0] -eq $hm)
                $chipB = New-Object Windows.Controls.Border
                $chipB.Tag = $mc[0]; $chipB.Cursor = 'Hand'
                $chipB.CornerRadius = [Windows.CornerRadius]::new(6)
                $chipB.Padding = [Windows.Thickness]::new(7, 2, 7, 2)
                $chipB.Margin = [Windows.Thickness]::new(2, 0, 0, 0)
                $chipB.Background = if ($isSelChip) { $selBgBrush } else { [Windows.Media.Brushes]::Transparent }
                $chipT = New-Object Windows.Controls.TextBlock
                $chipT.Text = $mc[1]; $chipT.FontSize = 11
                $chipT.Foreground = if ($isSelChip) { (New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#FFFFFF'))) } else { (New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#7C7C74'))) }
                $chipB.Child = $chipT
                $chipB.Add_MouseLeftButtonUp({ param($s, $e) $script:StatsHeatMetric = [string]$s.Tag; Render-Stats; $e.Handled = $true })
                [void]$chipHost.Children.Add($chipB)
            }
            $leg = $daySection.FindName('HeatLegend')
            $lt1 = New-Object Windows.Controls.TextBlock
            $lt1.Text = 'меньше'; $lt1.FontSize = 10.5; $lt1.Foreground = (New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#7C7C74'))); $lt1.Margin = [Windows.Thickness]::new(0, 0, 4, 0)
            [void]$leg.Children.Add($lt1)
            foreach ($lv in 0..4) {
                $lc = New-Object Windows.Controls.Border
                $lc.Width = 10; $lc.Height = 10; $lc.CornerRadius = [Windows.CornerRadius]::new(2); $lc.Margin = [Windows.Thickness]::new(1.5, 0, 1.5, 0)
                $lhex = if ($lv -eq 0) { '#2A2927' } else { & $lerpHex '#2A2927' $accentColor ($lvlT[$lv - 1]) }
                $lc.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($lhex))
                [void]$leg.Children.Add($lc)
            }
            $lt2 = New-Object Windows.Controls.TextBlock
            $lt2.Text = 'больше'; $lt2.FontSize = 10.5; $lt2.Foreground = (New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#7C7C74'))); $lt2.Margin = [Windows.Thickness]::new(4, 0, 0, 0)
            [void]$leg.Children.Add($lt2)

            $rt = $daySection.FindName('RecordText')
            if ($recText) { $rt.Text = $recText } else { $rt.Visibility = 'Collapsed' }
            $hs = $daySection.FindName('HeatScroll')
            if ($calMode) { $hs.HorizontalScrollBarVisibility = 'Disabled'; $hs.VerticalScrollBarVisibility = 'Auto'; $hs.MaxHeight = 264 }
            $hs.Add_Loaded({ param($s, $e) $s.ScrollToRightEnd(); $s.ScrollToBottom() })
            $hs.Add_PreviewMouseWheel({
                param($s, $e)
                if ($s.ScrollableHeight -gt 0) {
                    $atTop = ($s.VerticalOffset -le 0 -and $e.Delta -gt 0)
                    $atBot = ($s.VerticalOffset -ge $s.ScrollableHeight -and $e.Delta -lt 0)
                    if (-not ($atTop -or $atBot)) {
                        $s.ScrollToVerticalOffset($s.VerticalOffset - $e.Delta / 2.5)
                        $e.Handled = $true
                        return
                    }
                }
                $e.Handled = $true
                $ev = New-Object Windows.Input.MouseWheelEventArgs ($e.MouseDevice, $e.Timestamp, $e.Delta)
                $ev.RoutedEvent = [Windows.UIElement]::MouseWheelEvent
                $ev.Source = $s
                ([Windows.UIElement]$s.Parent).RaiseEvent($ev)
            })
        }

        $script:StatsDayContext = [pscustomobject]@{
            Cells        = $dayCells
            DetailBox    = $daySection.FindName('DayDetailBox')
            DetailDate   = $daySection.FindName('DayDetailDate')
            DetailTokens = $daySection.FindName('DayDetailTokens')
            DetailSub    = $daySection.FindName('DayDetailSub')
            DetailAccs   = $daySection.FindName('DayDetailAccs')
        }
        if ($script:StatsPeriod -eq 'today') { $script:StatsSelectedDay = $today.ToString('yyyy-MM-dd') }
        Update-SelectedStatsDay
        [void]$StatsBody.Children.Add($daySection)
    }

    # по аккаунтам (в режиме общей статистики)
    if ($isAllMode -and $data.PSObject.Properties['acc_rows']) {
        $accs = @{}
        foreach ($ar in @($data.acc_rows | Where-Object {
            if (-not $_ -or $_.d -lt $fromStr) { return $false }
            $isCdx = ([string]$_.a -like 'codex:*')
            if ($isCdx) { return $incCodex } else { return $incGemini }
        })) {
            if (-not $accs.ContainsKey($ar.a)) {
                $accs[$ar.a] = [pscustomobject]@{ A = [string]$ar.a; IsCodex = ([string]$ar.a -like 'codex:*'); N = 0.0; In = 0.0; Out = 0.0; Cache = 0.0; Cw = 0.0; Gen = 0.0; Cost = 0.0 }
            }
            $x = $accs[$ar.a]
            $arCw = if ($ar.PSObject.Properties['cw']) { [double]$ar.cw } else { 0.0 }
            $arM = if ($ar.PSObject.Properties['m']) { [string]$ar.m } else { '' }
            $arName = if ($ar.PSObject.Properties['name']) { [string]$ar.name } else { '' }
            $arRate = Get-ModelPricing $arM $arName
            $arCost = (Get-TokenCost $ar.'in' $ar.cache $arCw $ar.out $arRate).Total
            $x.N += $ar.n; $x.In += $ar.'in'; $x.Out += $ar.out; $x.Cache += $ar.cache; $x.Cw += $arCw; $x.Gen += $ar.gen; $x.Cost += $arCost
        }
        $accList = @($accs.Values | Sort-Object { $_.In + $_.Cache + $_.Out } -Descending)
        if ($accList.Count) {
            $maxAccTok = ($accList | ForEach-Object { $_.In + $_.Cache + $_.Out } | Measure-Object -Maximum).Maximum
            $secTitle = if ($script:StatsProvider -eq 'codex') { 'По окружениям' } else { 'По аккаунтам' }
            $accView = Add-StatsSectionHeader $secTitle 'accs'
            $accCards = ''
            $accMap = [ordered]@{}
            $accItems = @()
            foreach ($x in $accList) {
                $tok = $x.In + $x.Cache + $x.Out
                $frac = if ($maxAccTok) { [math]::Max($tok / $maxAccTok, 0.002) } else { 0.002 }
                $aName = Get-StatsAccountLabel $x.A
                $aParts = @("$(Format-Num $x.N) $(Get-Plural ([int]$x.N) 'запрос' 'запроса' 'запросов')", "вход $(Format-Num $x.In)", "из кеша $(Format-Num $x.Cache)", "выход $(Format-Num $x.Out)")
                if ($x.Gen -gt 0) { $aParts += "генерация $(Format-Secs $x.Gen)" }
                $aLine = $aParts -join ' · '
                $aRight = "$(Format-Num $tok) токенов · ~$(Format-Usd $x.Cost)"
                $aTokTxt = "$(Format-Num $tok) токенов"
                $aCostTxt = "~$(Format-Usd $x.Cost)"
                $accBarColor = if ($x.IsCodex) { '#22BC88' } else { $script:Theme.Accent }
                $accCardXaml = @"
<Border Background="#181816" BorderBrush="#292927" BorderThickness="1" CornerRadius="10" Padding="12,10" Margin="0,0,0,8">
  <StackPanel>
    <Grid>
      <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
      <TextBlock Text="$(Esc $aName)" FontWeight="SemiBold" Foreground="#D7D4CD" TextTrimming="CharacterEllipsis"/>
      <TextBlock Grid.Column="1" Margin="8,0,0,0"><Run Text="$(Esc $aTokTxt)" Foreground="#A2A19C"/><Run Text=" · " Foreground="#5A5955"/><Run Text="$(Esc $aCostTxt)" Foreground="#22BC88" FontWeight="SemiBold"/></TextBlock>
    </Grid>
    <Grid Height="5" Margin="0,8,0,8">
      <Border CornerRadius="2.5" Background="#2A2927"/>
      <Grid>
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="$($frac.ToString('0.###', $inv))*"/>
          <ColumnDefinition Width="$((1.0 - $frac + 0.0001).ToString('0.####', $inv))*"/>
        </Grid.ColumnDefinitions>
        <Border CornerRadius="2.5" Background="$accBarColor"/>
      </Grid>
    </Grid>
    <TextBlock Text="$(Esc $aLine)" FontSize="11.5" Foreground="#A2A19C" TextWrapping="Wrap"/>
  </StackPanel>
</Border>
"@
                $accMap[[string]$x.A] = $accCardXaml
                if ($accView -ne 'candle') { $accCards += $accCardXaml }
                $accItems += [pscustomobject]@{
                    Key = [string]$x.A; Label = $aName; Tok = $tok; ValText = (Format-Num $tok); Hex = $accBarColor
                    Tip = "$aName`n$aRight`n$($aLine -replace ' · ', "`n")"
                }
            }
            if ($accView -eq 'candle') {
                Add-StatsCandles $accItems $accMap 'accs'
            } else {
                Add-StatsXaml $accCards
            }
        }
    }

    # по моделям (сгруппировано по базовой модели с распределением по уровням мышления)
    $list = @($modelGroups.Values | Sort-Object { $_.In + $_.Cache + $_.Out } -Descending)
    if (-not $list.Count) {
        Add-StatsXaml "<TextBlock Text=`"За этот период запросов к моделям не было.`" Foreground=`"#A2A19C`" Margin=`"2,14,0,0`"/>"
    } else {
        $maxTok = ($list | ForEach-Object { $_.In + $_.Cache + $_.Out } | Measure-Object -Maximum).Maximum
        $view = Add-StatsSectionHeader 'По моделям' 'models'
        $cards = ''
        $cardMap = [ordered]@{}
        foreach ($m in $list) {
            $tok = $m.In + $m.Cache + $m.Out
            $frac = if ($maxTok) { [math]::Max($tok / $maxTok, 0.002) } else { 0.002 }
            $line1 = "$(Format-Num $m.N) $(Get-Plural ([int]$m.N) 'запрос' 'запроса' 'запросов') · вход $(Format-Num $m.In) · из кеша $(Format-Num $m.Cache) · выход $(Format-Num $m.Out)"
            $parts = @()
            if ($m.Think) { $parts += "размышления $(Format-Num $m.Think)" }
            if ($m.N -and $m.Ttft -gt 0) { $parts += "первый токен ~$(Format-Secs ($m.Ttft / $m.N))" }
            if ($m.Gen -gt 0) { $parts += "генерация $(Format-Secs $m.Gen)" }
            if ($m.Cr) { $parts += "кредиты $(Format-Num $m.Cr)" }

            $rateTip = "Тариф API за 1M: вход $(Format-Usd $m.Rate.In) · кеш $(Format-Usd $m.Rate.Cache) · выход $(Format-Usd $m.Rate.Out)"
            if ($m.Rate.Cw -gt 0) { $rateTip += " · запись кеша $(Format-Usd $m.Rate.Cw)" }
            if ($m.Rate.Approx) { $rateTip += ' (ориентировочный)' }

            $barColor = if ($m.IsGpt -or $script:StatsProvider -eq 'codex') { '#22BC88' } else { $script:Theme.Accent }
            $subBarColor = if ($m.IsGpt -or $script:StatsProvider -eq 'codex') { '#0CA370' } else { $script:Theme.Sub }

            $lvlList = @($m.Levels.Values | Sort-Object { $_.In + $_.Cache + $_.Out } -Descending)
            $titleText = if ($lvlList.Count -eq 1 -and $lvlList[0].RawLevel) { "$($m.Group) ($($lvlList[0].RawLevel))" } else { $m.Group }
            $subXaml = ''
            if ($lvlList.Count -gt 1) {
                $subRows = ''
                foreach ($lv in $lvlList) {
                    $lvTok = $lv.In + $lv.Cache + $lv.Out
                    $share = if ($tok -gt 0) { $lvTok / $tok } else { 0.0 }
                    $sharePct = [int][math]::Round($share * 100)
                    $lvBar = [math]::Max($share, 0.004)
                    $lvLeftStat = "$sharePct% · $(Format-Num $lvTok)"
                    $lvCostTxt = "~$(Format-Usd $lv.Cost)"
                    $lvTip = "$($lv.Level): $(Format-Num $lv.N) $(Get-Plural ([int]$lv.N) 'запрос' 'запроса' 'запросов') · вход $(Format-Num $lv.In) · кеш $(Format-Num $lv.Cache) · выход $(Format-Num $lv.Out)"
                    if ($lv.Gen -gt 0) { $lvTip += " · генерация $(Format-Secs $lv.Gen)" }
                    $subRows += @"
<StackPanel Margin="0,6,0,0" ToolTip="$(Esc $lvTip)" Background="Transparent">
  <Grid>
    <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
    <TextBlock Text="$(Esc $lv.Level)" FontSize="11.5" Foreground="#D7D4CD" FontWeight="SemiBold" TextTrimming="CharacterEllipsis"/>
    <TextBlock Grid.Column="1" FontSize="11" Margin="8,0,0,0"><Run Text="$(Esc $lvLeftStat)" Foreground="#A2A19C"/><Run Text=" · " Foreground="#5A5955"/><Run Text="$(Esc $lvCostTxt)" Foreground="#22BC88"/></TextBlock>
  </Grid>
  <Grid Height="3.5" Margin="0,3,0,0">
    <Border CornerRadius="1.75" Background="#232323"/>
    <Grid>
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="$($lvBar.ToString('0.###', $inv))*"/>
        <ColumnDefinition Width="$((1.0 - $lvBar + 0.0001).ToString('0.####', $inv))*"/>
      </Grid.ColumnDefinitions>
      <Border CornerRadius="1.75" Background="$subBarColor"/>
    </Grid>
  </Grid>
</StackPanel>
"@
                }
                $subXaml = "<Border BorderBrush=`"#232323`" BorderThickness=`"0,1,0,0`" Margin=`"0,8,0,0`" Padding=`"0,2,0,0`"><StackPanel>$subRows</StackPanel></Border>"
            }

            $mTokTxt = "$(Format-Num $tok) токенов"
            $mCostTxt = "~$(Format-Usd $m.Cost)"
            $line2Xaml = if ($parts.Count) { "<TextBlock Text=`"$(Esc ($parts -join ' · '))`" FontSize=`"11.5`" Foreground=`"#A2A19C`" TextWrapping=`"Wrap`" Margin=`"0,2,0,0`"/>" } else { '' }
            $cardXaml = @"
<Border Background="#181816" BorderBrush="#292927" BorderThickness="1" CornerRadius="10" Padding="12,10" Margin="0,0,0,8" ToolTip="$(Esc $rateTip)">
  <StackPanel>
    <Grid>
      <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
      <TextBlock Text="$(Esc $titleText)" FontWeight="SemiBold" Foreground="#D7D4CD" TextTrimming="CharacterEllipsis"/>
      <TextBlock Grid.Column="1" Margin="8,0,0,0"><Run Text="$(Esc $mTokTxt)" Foreground="#A2A19C"/><Run Text=" · " Foreground="#5A5955"/><Run Text="$(Esc $mCostTxt)" Foreground="#22BC88" FontWeight="SemiBold"/></TextBlock>
    </Grid>
    <Grid Height="5" Margin="0,8,0,8">
      <Border CornerRadius="2.5" Background="#2A2927"/>
      <Grid>
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="$($frac.ToString('0.###', $inv))*"/>
          <ColumnDefinition Width="$((1.0 - $frac + 0.0001).ToString('0.####', $inv))*"/>
        </Grid.ColumnDefinitions>
        <Border CornerRadius="2.5" Background="$barColor"/>
      </Grid>
    </Grid>
    <TextBlock Text="$(Esc $line1)" FontSize="11.5" Foreground="#A2A19C" TextWrapping="Wrap"/>
    $line2Xaml
    $subXaml
  </StackPanel>
</Border>
"@
            $cardMap[[string]$m.Group] = $cardXaml
            if ($view -ne 'candle') { $cards += $cardXaml }
        }
        if ($view -eq 'candle') {
            $items = @(foreach ($m in $list) {
                $tok = $m.In + $m.Cache + $m.Out
                $isG = ($m.IsGpt -or $script:StatsProvider -eq 'codex')
                $lvls = @($m.Levels.Values | Sort-Object { $_.In + $_.Cache + $_.Out } -Descending)
                $tipLines = @("$($m.Group)", "$(Format-Num $tok) токенов · ~$(Format-Usd $m.Cost)", "$(Format-Num $m.N) $(Get-Plural ([int]$m.N) 'запрос' 'запроса' 'запросов')")
                if ($lvls.Count -gt 1) {
                    foreach ($lv in $lvls) {
                        $lvT = $lv.In + $lv.Cache + $lv.Out
                        $tipLines += "$($lv.Level): $([int][math]::Round(100.0 * $lvT / [math]::Max($tok, 1)))% · $(Format-Num $lvT)"
                    }
                }
                [pscustomobject]@{
                    Key = [string]$m.Group; Label = (([string]$m.Group) -replace '^(Gemini|Claude)\s+', ''); Tok = $tok
                    ValText = (Format-Num $tok); Hex = $(if ($isG) { '#22BC88' } else { $script:Theme.Accent }); Tip = ($tipLines -join "`n")
                }
            })
            Add-StatsCandles $items $cardMap 'models'
        } else {
            Add-StatsXaml $cards
        }
    }

    $at = if ($data.At) { ([datetime]$data.At).ToString('HH:mm') } else { '' }
    $footNote = "По локальной истории на этом компьютере: удалённые сессии и другие устройства не учитываются. Стоимость по API ориентировочная. Посчитано в $at."
    if ($incCodex -and $data.PSObject.Properties['codex_sources'] -and $data.codex_sources) {
        $cs = $data.codex_sources
        $csParts = @()
        if ($cs.rollout -gt 0) { $csParts += "$($cs.rollout) сессий Codex" }
        if ($cs.sqlite -gt 0) { $csParts += "$($cs.sqlite) из БД Codex" }
        if ($cs.estimated -gt 0) { $csParts += "$($cs.estimated) оценочно" }
        if ($cs.catalog -gt 0) { $csParts += "$($cs.catalog) чатов каталога ChatGPT (активность)" }
        if ($csParts.Count) { $footNote += "`nCodex: " + ($csParts -join ' · ') + '.' }
    }
    Add-StatsXaml "<TextBlock Text=`"$(Esc $footNote)`" FontSize=`"11`" Foreground=`"#5A5955`" TextWrapping=`"Wrap`" Margin=`"2,6,0,6`"/>"
}

# --- диалоги ----------------------------------------------------------------------------
function Show-Dialog([string]$Title, [string]$Text, [string]$OkText, [switch]$Danger, $InputValue, $Action) {
    $DialogTitle.Text = $Title
    $DialogText.Text = $Text
    $DialogOk.Content = $OkText
    if ($Danger) { $DialogOk.Style = $Window.FindResource('DangerBtn') } else { $DialogOk.Style = $Window.FindResource('PrimaryBtn') }
    if ($null -ne $InputValue) {
        $DialogInput.Text = [string]$InputValue
        $DialogInput.Visibility = 'Visible'
    } else {
        $DialogInput.Visibility = 'Collapsed'
    }
    $script:DialogAction = $Action
    $DialogOverlay.Visibility = 'Visible'
    if ($DialogInput.Visibility -eq 'Visible') { [void]$DialogInput.Focus(); $DialogInput.SelectAll() } else { [void]$DialogCancel.Focus() }
}

function Confirm-Dialog {
    $a = $script:DialogAction
    $DialogOverlay.Visibility = 'Collapsed'
    if (-not $a) { return }
    switch ($a.Kind) {
        'delete'      { [void](Invoke-Pgrav 'delete' $a.Name @('delete', $a.Name, '-f')) }
        'desc'        { Set-Description $a.Name $DialogInput.Text }
        'closeall'    { Stop-All }
        'codexdesc'   { Set-CodexDescription $a.Name $DialogInput.Text }
        'codexunlink' { Remove-CodexEnv $a.Name $false }
        'codexdelete' { Remove-CodexEnv $a.Name $true }
    }
    $script:DialogAction = $null
}

function Select-FolderDialog([string]$title, [string]$initialDir) {
    Add-Type -AssemblyName System.Windows.Forms
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = $title
    $dlg.ShowNewFolderButton = $true
    if ($initialDir -and (Test-Path $initialDir)) { $dlg.SelectedPath = $initialDir }
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $dlg.SelectedPath }
    return $null
}

function Select-ExeDialog([string]$title, [string]$initialPath) {
    Add-Type -AssemblyName System.Windows.Forms
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Title = $title
    $dlg.Filter = 'Приложения (*.exe)|*.exe|Все файлы (*.*)|*.*'
    if ($initialPath -and (Test-Path $initialPath)) { $dlg.InitialDirectory = Split-Path $initialPath -Parent }
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $dlg.FileName }
    return $null
}

function Select-ColorDialog([string]$currentHex) {
    Add-Type -AssemblyName System.Windows.Forms
    $dlg = New-Object System.Windows.Forms.ColorDialog
    $dlg.FullOpen = $true
    $dlg.AnyColor = $true
    try { $dlg.Color = [System.Drawing.ColorTranslator]::FromHtml($currentHex) } catch {}
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        return ('#{0:X2}{1:X2}{2:X2}' -f $dlg.Color.R, $dlg.Color.G, $dlg.Color.B)
    }
    return $null
}

function Update-CodexDetect {
    $raw = $CodexPathInput.Text.Trim()
    if (-not $raw) { $CodexDetectBox.Visibility = 'Collapsed'; return }
    $info = Resolve-CodexFolder $raw
    if (-not $info) { $CodexDetectBox.Visibility = 'Collapsed'; return }
    $CodexDetectBox.Visibility = 'Visible'
    if (-not $info.Exists) {
        $CodexDetectBox.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#2A2925'))
        $CodexDetectBox.BorderBrush = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#AD800B'))
        $CodexDetectText.Foreground = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#EABA34'))
        $CodexDetectText.Text = 'Папка не найдена по указанному пути.'
        return
    }
    if ($info.Auth.HasAuth) {
        $CodexDetectBox.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#11372A'))
        $CodexDetectBox.BorderBrush = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#0CA370'))
        $CodexDetectText.Foreground = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#19C58D'))
        $who = @()
        if ($info.Auth.Email) { $who += $info.Auth.Email }
        if ($info.Auth.Plan) { $who += $info.Auth.Plan }
        $whoText = if ($who.Count) { $who -join ' · ' } else { 'auth.json найден' }
        $CodexDetectText.Text = "Найден готовый вход: $whoText — повторный вход не потребуется.`nCODEX_HOME: $($info.CodexHome)"
    } else {
        $CodexDetectBox.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#2A2925'))
        $CodexDetectBox.BorderBrush = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#AD800B'))
        $CodexDetectText.Foreground = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#EABA34'))
        $CodexDetectText.Text = "Папка найдена, но auth.json пока отсутствует (после запуска потребуется вход).`nCODEX_HOME: $($info.CodexHome)"
    }
    if ($info.UserDataDir -and -not $CodexUserDataInput.Text.Trim()) {
        $CodexUserDataInput.Text = $info.UserDataDir
    }
    if (-not $CodexNameInput.Text.Trim()) {
        $leaf = Split-Path $info.InputPath -Leaf
        if ($leaf -eq '.codex' -or $leaf -eq 'codex-home') { $leaf = Split-Path (Split-Path $info.InputPath -Parent) -Leaf }
        $clean = ($leaf -replace '[^A-Za-z0-9._-]', '-').Trim('-')
        if (-not $clean -and $info.Auth.Email) { $clean = (($info.Auth.Email -split '@')[0] -replace '[^A-Za-z0-9._-]', '-') }
        if ($clean -and $clean -match '^[A-Za-z0-9]') { $CodexNameInput.Text = $clean }
    }
}

function Show-CodexCreate {
    $CodexModeConnect.IsChecked = $true
    $CodexConnectFields.Visibility = 'Visible'
    $CodexPathInput.Text = ''
    $CodexUserDataInput.Text = ''
    $CodexNameInput.Text = ''
    $CodexDescInput.Text = ''
    $CodexDetectBox.Visibility = 'Collapsed'
    $CodexError.Visibility = 'Collapsed'
    $CodexLaunchCheck.IsChecked = $false
    $CodexOk.Content = 'Подключить'
    $CodexOverlay.Visibility = 'Visible'
    [void]$CodexPathInput.Focus()
}

function Submit-CodexCreate {
    $name = $CodexNameInput.Text.Trim()
    $desc = ($CodexDescInput.Text.Trim()) -replace '["%]', ''
    $isConnect = [bool]$CodexModeConnect.IsChecked

    $err = $null
    if ($name -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$') {
        $err = 'Имя: только латиница, цифры, точка, _ и -, начинается с буквы или цифры.'
    } elseif ($name -eq '__main__' -or $name -eq '__all__') {
        $err = 'Это системное имя, выберите другое.'
    } elseif (@($script:CodexRuntime | Where-Object { -not $_.IsMain -and $_.Name -ieq $name }).Count -gt 0) {
        $err = "Окружение Codex «$name» уже есть."
    }

    $codexHome = ''
    $userDataDir = ''
    if (-not $err) {
        if ($isConnect) {
            $rawPath = $CodexPathInput.Text.Trim()
            if (-not $rawPath) { $err = 'Укажите папку существующего окружения (CODEX_HOME).' }
            else {
                $info = Resolve-CodexFolder $rawPath
                if (-not $info -or -not $info.Exists) {
                    $err = "Папка не найдена: $rawPath"
                } else {
                    $codexHome = $info.CodexHome
                    $udRaw = $CodexUserDataInput.Text.Trim().Trim('"')
                    if ($udRaw) {
                        try { $userDataDir = [IO.Path]::GetFullPath($udRaw) } catch { $userDataDir = $udRaw }
                    } elseif ($info.UserDataDir) {
                        $userDataDir = $info.UserDataDir
                    } else {
                        $userDataDir = Join-Path $script:CodexUserDataRoot $name
                    }
                }
            }
        } else {
            $profDir = Join-Path $script:CodexProfilesDir $name
            $codexHome = Join-Path $profDir 'codex-home'
            $userDataDir = Join-Path $profDir 'user-data'
            try {
                New-Item -ItemType Directory -Force $codexHome | Out-Null
                New-Item -ItemType Directory -Force $userDataDir | Out-Null
                $cfgFile = Join-Path $codexHome 'config.toml'
                if (-not (Test-Path $cfgFile)) {
                    [IO.File]::WriteAllText($cfgFile, "cli_auth_credentials_store = `"file`"`r`n", (New-Object Text.UTF8Encoding($false)))
                }
            } catch {
                $err = "Не удалось создать папки профиля: $($_.Exception.Message)"
            }
        }
    }

    if ($err) { $CodexError.Text = $err; $CodexError.Visibility = 'Visible'; return }

    $script:CodexEnvs = @($script:CodexEnvs) + @([pscustomobject]@{
        Name        = $name
        Desc        = $desc
        CodexHome   = $codexHome
        UserDataDir = $userDataDir
        Linked      = $isConnect
    })
    Save-Cache
    Load-CodexEnvs
    $CodexOverlay.Visibility = 'Collapsed'
    $script:LastSig = ''
    Render

    $cid = "codex:$name"
    if ($CodexLaunchCheck.IsChecked) {
        if (Invoke-CodexLaunch $cid) {
            $script:Pending[$cid] = @{ State = 'starting'; Since = Get-Date }
            Render
        }
    } else {
        if ($isConnect) { Show-Toast "Окружение Codex «$name» подключено без повторного входа." }
        else { Show-Toast "Окружение Codex «$name» создано." }
    }
}

function Show-CodexAppSettings {
    $app = Resolve-CodexApp -Refresh
    if ($app) { $CodexAppDetectedText.Text = "Сейчас используется: $($app.Desc)" }
    else { $CodexAppDetectedText.Text = 'Codex Desktop не обнаружен автоматически. Установите Codex из Microsoft Store или укажите путь к Codex.exe ниже.' }
    $CodexBinInput.Text = $script:CodexBin
    $CodexAppOverlay.Visibility = 'Visible'
    [void]$CodexBinInput.Focus()
}

function Save-CodexAppSettings {
    $val = $CodexBinInput.Text.Trim().Trim('"')
    if ($val -and -not (Test-Path $val)) {
        Show-Toast "Файл не найден: $val" -IsError
        return
    }
    $script:CodexBin = $val
    $script:CodexApp = $null
    $app = Resolve-CodexApp -Refresh
    Save-Cache
    $CodexAppOverlay.Visibility = 'Collapsed'
    if ($app) { Show-Toast "Codex: $($app.Desc)" }
    else { Show-Toast 'Путь сброшен. Codex не найден автоматически.' -IsError }
}

function Apply-EnabledServices([switch]$NoSave) {
    if (-not $script:EnabledServices -or -not @($script:EnabledServices).Count) {
        $script:EnabledServices = @('gemini')
    }
    $gOn = Test-ServiceEnabled 'gemini'
    $cOn = Test-ServiceEnabled 'codex'
    $TabGemini.Visibility = if ($gOn) { 'Visible' } else { 'Collapsed' }
    $TabCodex.Visibility = if ($cOn) { 'Visible' } else { 'Collapsed' }
    $ProviderBar.Visibility = if ($gOn -and $cOn) { 'Visible' } else { 'Collapsed' }

    if ($gOn -and $cOn) { $BtnStatsAll.ToolTip = 'Общая статистика по всем аккаунтам (Gemini + Codex)' }
    elseif ($cOn) { $BtnStatsAll.ToolTip = 'Общая статистика по всем окружениям Codex' }
    else { $BtnStatsAll.ToolTip = 'Общая статистика по всем аккаунтам Gemini' }

    if (-not (Test-ServiceEnabled $script:Provider)) {
        $fallback = if ($gOn) { 'gemini' } else { 'codex' }
        Set-Provider $fallback -NoSave:$NoSave
    } else {
        $script:LastSig = ''
        Render
    }
}

function Update-AppSettingsState {
    $g = [bool]$AppSvcGemini.IsChecked
    $c = [bool]$AppSvcCodex.IsChecked
    $any = ($g -or $c)
    $AppSettingsHint.Visibility = if ($any) { 'Collapsed' } else { 'Visible' }
    $AppSettingsSave.IsEnabled = $any
    $AppCodexPathBtn.Visibility = if ($c) { 'Visible' } else { 'Collapsed' }
}

# --- автообновление по GitHub Releases -----------------------------------------
function ConvertTo-SemVer([string]$raw) {
    $s = ([string]$raw).Trim()
    if (-not $s) { return $null }
    if ($s -match '^[vV](.+)$') { $s = $Matches[1].Trim() }
    $pre = ''
    if ($s -match '^([0-9]+(?:\.[0-9]+){0,3})(?:-(.+))?$') {
        $core = $Matches[1]
        if ($Matches[2]) { $pre = $Matches[2].Trim() }
    } else {
        return $null
    }
    $parts = @($core.Split('.') | ForEach-Object { [int]$_ })
    while ($parts.Count -lt 3) { $parts += 0 }
    if ($parts.Count -eq 3) { $ver = [version]::new($parts[0], $parts[1], $parts[2]) }
    else { $ver = [version]::new($parts[0], $parts[1], $parts[2], $parts[3]) }
    return [pscustomobject]@{ Ver = $ver; Pre = $pre; Raw = $s }
}

function Compare-AppVersion([string]$remoteTag, [string]$localVer) {
    $r = ConvertTo-SemVer $remoteTag
    $l = ConvertTo-SemVer $localVer
    if (-not $r -or -not $l) { return 0 }
    $c = $r.Ver.CompareTo($l.Ver)
    if ($c -ne 0) { return [math]::Sign($c) }
    if (-not $r.Pre -and $l.Pre) { return 1 }
    if ($r.Pre -and -not $l.Pre) { return -1 }
    return [math]::Sign([string]::Compare($r.Pre, $l.Pre, [StringComparison]::OrdinalIgnoreCase))
}

$UpdateCheckScript = {
    param([string]$Repo, [string]$LocalVer)
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    } catch {}
    $url = "https://api.github.com/repos/$Repo/releases/latest"
    $headers = @{
        'User-Agent' = "MultiGravity/$LocalVer"
        'Accept'     = 'application/vnd.github+json'
    }
    try {
        $rel = Invoke-RestMethod -Uri $url -Headers $headers -TimeoutSec 10 -ErrorAction Stop
        $tag = [string]$rel.tag_name
        if (-not $tag) { return [pscustomobject]@{ Ok = $true; NoRelease = $true } }
        $zipUrl = ''
        if ($rel.PSObject.Properties['assets'] -and $rel.assets) {
            $zips = @($rel.assets | Where-Object { $_.name -like '*.zip' -and $_.browser_download_url })
            $pref = $zips | Where-Object { $_.name -like '*multigravity*' } | Select-Object -First 1
            if ($pref) { $zipUrl = [string]$pref.browser_download_url }
            elseif ($zips.Count -eq 1) { $zipUrl = [string]$zips[0].browser_download_url }
        }
        if (-not $zipUrl) {
            $zipUrl = "https://github.com/$Repo/archive/refs/tags/$tag.zip"
        }
        return [pscustomobject]@{
            Ok          = $true
            NoRelease   = $false
            Tag         = $tag
            Name        = $(if ($rel.name) { [string]$rel.name } else { $tag })
            Body        = [string]$rel.body
            HtmlUrl     = $(if ($rel.html_url) { [string]$rel.html_url } else { "https://github.com/$Repo/releases/tag/$tag" })
            ZipUrl      = $zipUrl
            PublishedAt = [string]$rel.published_at
        }
    } catch {
        $code = 0
        $apiErr = $_.Exception.Message
        try {
            if ($_.Exception.Response -and $_.Exception.Response.StatusCode) {
                $code = [int]$_.Exception.Response.StatusCode
            }
        } catch {}
        if ($code -eq 404) {
            return [pscustomobject]@{ Ok = $true; NoRelease = $true }
        }
        # Фолбэк через веб-страницу GitHub (не упирается в лимит 60 req/h api.github.com на общих VPN IP)
        try {
            $webResp = Invoke-WebRequest -Uri "https://github.com/$Repo/releases/latest" -Headers @{ 'User-Agent' = "MultiGravity/$LocalVer" } -UseBasicParsing -TimeoutSec 12 -ErrorAction Stop
            $finalUrl = [string]$webResp.BaseResponse.ResponseUri.AbsoluteUri
            if ($finalUrl -match '/releases/tag/([^/?#]+)') {
                $tag = [Uri]::UnescapeDataString($Matches[1])
                $html = [string]$webResp.Content
                $relName = $tag
                if ($html -match '(?s)<h1[^>]*class="[^"]*d-inline[^"]*"[^>]*>(.*?)</h1>') {
                    $parsedTitle = [Net.WebUtility]::HtmlDecode(($Matches[1] -replace '<[^>]+>', '')).Trim()
                    if ($parsedTitle) { $relName = $parsedTitle }
                }
                $relBody = ''
                if ($html -match '(?s)<div[^>]*class="[^"]*markdown-body[^"]*"[^>]*>(.*?)</div>') {
                    $b = $Matches[1]
                    $b = $b -replace '(?i)</?(p|div|h[1-6]|tr|br)\b[^>]*>', "`n"
                    $b = $b -replace '(?i)<li[^>]*>', "`n- "
                    $b = [Net.WebUtility]::HtmlDecode(($b -replace '<[^>]+>', ''))
                    $relBody = ($b -replace "[ \t]+", ' ' -replace "(\r?\n\s*){2,}", "`n").Trim()
                }
                return [pscustomobject]@{
                    Ok          = $true
                    NoRelease   = $false
                    Tag         = $tag
                    Name        = $relName
                    Body        = $relBody
                    HtmlUrl     = "https://github.com/$Repo/releases/tag/$tag"
                    ZipUrl      = "https://github.com/$Repo/archive/refs/tags/$tag.zip"
                    PublishedAt = ''
                }
            }
            if ($finalUrl -match '/releases/?$') {
                return [pscustomobject]@{ Ok = $true; NoRelease = $true }
            }
        } catch {}
        if ($code -eq 403) { $apiErr = 'GitHub API ограничил запросы с этого IP (403). Попробуйте позже.' }
        return [pscustomobject]@{ Ok = $false; Error = $apiErr; StatusCode = $code }
    }
}

$UpdateApplyScript = {
    param([string]$AppDir, [string]$Tag, [string]$ZipUrl, [string]$LocalVer, [string]$TempBase)
    $gitCmd = Get-Command git -ErrorAction SilentlyContinue
    $hasGit = [IO.Directory]::Exists((Join-Path $AppDir '.git')) -and ($null -ne $gitCmd)
    if ($hasGit) {
        $runGit = {
            param([string]$gitArgs)
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $gitCmd.Source
            $psi.Arguments = "-c safe.directory=* -C `"$AppDir`" $gitArgs"
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $p = [System.Diagnostics.Process]::Start($psi)
            $out = $p.StandardOutput.ReadToEnd()
            $err = $p.StandardError.ReadToEnd()
            $p.WaitForExit()
            return [pscustomobject]@{ Code = $p.ExitCode; Out = $out; Err = $err }
        }
        try {
            $st = & $runGit 'status --porcelain --untracked-files=no'
            if ($st.Code -ne 0) {
                return [pscustomobject]@{ Ok = $false; Error = "Не удалось проверить статус Git: $($st.Err.Trim())" }
            }
            if ($st.Out.Trim()) {
                return [pscustomobject]@{ Ok = $false; Error = 'В папке MultiGravity есть незакоммиченные изменения. Сохраните или откатите их в Git перед обновлением.' }
            }
            $ft = & $runGit 'fetch origin --tags'
            if ($ft.Code -ne 0) {
                return [pscustomobject]@{ Ok = $false; Error = "Не удалось загрузить релиз через git fetch: $($ft.Err.Trim())" }
            }
            $br = & $runGit 'symbolic-ref --short -q HEAD'
            $branch = $br.Out.Trim()
            if ($branch) {
                $mg = & $runGit "merge --ff-only $Tag"
                if ($mg.Code -ne 0) {
                    $msg = ($mg.Err + ' ' + $mg.Out).Trim()
                    return [pscustomobject]@{ Ok = $false; Error = "Не удалось выполнить fast-forward до $Tag ($msg). Обновите репозиторий вручную." }
                }
            } else {
                $co = & $runGit "checkout --quiet $Tag"
                if ($co.Code -ne 0) {
                    return [pscustomobject]@{ Ok = $false; Error = "Не удалось переключиться на $Tag ($($co.Err.Trim()))." }
                }
            }
            return [pscustomobject]@{ Ok = $true; Mode = 'git'; Tag = $Tag }
        } catch {
            return [pscustomobject]@{ Ok = $false; Error = "Ошибка Git: $($_.Exception.Message)" }
        }
    }

    # Установка из ZIP-архива релиза (если скачано без .git)
    $stageRoot = [IO.Path]::GetFullPath($TempBase)
    $appRoot = [IO.Path]::GetFullPath($AppDir)
    $stage = Join-Path $stageRoot ('update-' + [guid]::NewGuid().ToString('N'))
    $zipFile = Join-Path $stage 'release.zip'
    $extDir = Join-Path $stage 'extracted'
    try {
        [void][IO.Directory]::CreateDirectory($stage)
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $headers = @{ 'User-Agent' = "MultiGravity/$LocalVer" }
        Invoke-WebRequest -Uri $ZipUrl -Headers $headers -OutFile $zipFile -UseBasicParsing -TimeoutSec 60 -ErrorAction Stop

        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [System.IO.Compression.ZipFile]::ExtractToDirectory($zipFile, $extDir)

        $srcRoot = $extDir
        if (-not [IO.File]::Exists((Join-Path $srcRoot 'launcher.ps1'))) {
            $firstDir = [IO.Directory]::GetDirectories($extDir) | Select-Object -First 1
            if ($firstDir -and [IO.File]::Exists((Join-Path $firstDir 'launcher.ps1'))) {
                $srcRoot = $firstDir
            } else {
                return [pscustomobject]@{ Ok = $false; Error = 'В архиве релиза не найден launcher.ps1.' }
            }
        }

        $tokens = $null; $errs = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile((Join-Path $srcRoot 'launcher.ps1'), [ref]$tokens, [ref]$errs)
        if ($errs -and $errs.Count -gt 0) {
            return [pscustomobject]@{ Ok = $false; Error = 'Скачанный launcher.ps1 повреждён (ошибка синтаксиса). Обновление отменено.' }
        }

        $skipTop = @('.git', '.horizon-cache', 'Microsoft', '__pycache__', 'multigravity.ico')
        $copyDir = $null
        $copyDir = {
            param([string]$from, [string]$to, [bool]$isRoot)
            [void][IO.Directory]::CreateDirectory($to)
            foreach ($f in [IO.Directory]::GetFiles($from)) {
                $name = [IO.Path]::GetFileName($f)
                if ($isRoot -and ($skipTop -contains $name)) { continue }
                [IO.File]::Copy($f, (Join-Path $to $name), $true)
            }
            foreach ($d in [IO.Directory]::GetDirectories($from)) {
                $name = [IO.Path]::GetFileName($d)
                if ($isRoot -and ($skipTop -contains $name)) { continue }
                & $copyDir $d (Join-Path $to $name) $false
            }
        }
        & $copyDir $srcRoot $appRoot $true
        return [pscustomobject]@{ Ok = $true; Mode = 'zip'; Tag = $Tag }
    } catch {
        return [pscustomobject]@{ Ok = $false; Error = "Не удалось скачать или распаковать обновление: $($_.Exception.Message)" }
    } finally {
        try { if ([IO.Directory]::Exists($stage)) { [IO.Directory]::Delete($stage, $true) } } catch {}
    }
}

function Update-UpdateUi {
    $hasUpdate = ($null -ne $script:UpdateInfo)
    if ($BtnSettingsDot) {
        $BtnSettingsDot.Visibility = if ($hasUpdate) { 'Visible' } else { 'Collapsed' }
    }
    if ($UpdateBanner) {
        $showBanner = $hasUpdate -and ($script:UpdateDismissed -ne $script:UpdateInfo.Tag)
        if ($showBanner) {
            $UpdateBannerTitle.Text = "Доступно обновление $($script:UpdateInfo.Tag)"
            $sub = if ($script:UpdateInfo.Name -and $script:UpdateInfo.Name -ne $script:UpdateInfo.Tag) { $script:UpdateInfo.Name } else { "Текущая версия v$($script:AppVersion)" }
            $UpdateBannerSub.Text = $sub
            $UpdateBanner.Visibility = 'Visible'
        } else {
            $UpdateBanner.Visibility = 'Collapsed'
        }
    }
    if ($AppUpdateVerSub) {
        $AppUpdateVerSub.Text = "Текущая версия: v$($script:AppVersion)"
    }
    if ($AppSettingsVerText) {
        $AppSettingsVerText.Text = "Параметры хаба · v$($script:AppVersion)"
    }
    if ($AppUpdateStatus) {
        $txt = $script:UpdateStatusText
        $tone = $script:UpdateStatusTone
        if (-not $txt) {
            if ($hasUpdate) { $txt = "Доступна версия $($script:UpdateInfo.Tag)"; $tone = 'accent' }
            elseif ($script:UpdateCheckAt -gt [datetime]::MinValue) { $txt = "Проверено в $($script:UpdateCheckAt.ToLocalTime().ToString('HH:mm'))"; $tone = 'muted' }
            else { $txt = 'Обновления ещё не проверялись'; $tone = 'muted' }
        }
        $fgHex = switch ($tone) { 'ok' { '#22BC88' } 'accent' { $script:Theme.Accent } 'err' { '#E08161' } default { '#A2A19C' } }
        $AppUpdateStatus.Text = $txt
        $AppUpdateStatus.Foreground = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($fgHex))
    }
    if ($AppOpenUpdateBtn) {
        $AppOpenUpdateBtn.Visibility = if ($hasUpdate) { 'Visible' } else { 'Collapsed' }
    }
    if ($AppCheckUpdateBtn) {
        $checking = ($null -ne $script:UpdateAsync)
        $AppCheckUpdateBtn.IsEnabled = (-not $checking) -and (-not $script:UpdateApplying)
        $AppCheckUpdateBtn.Content = if ($checking) { 'Проверка…' } else { 'Проверить' }
    }
}

function Start-UpdateCheck([switch]$Manual) {
    if ($script:UpdateAsync -or $script:UpdateApplying) { return }
    $script:UpdateManual = [bool]$Manual
    if ($Manual) {
        $script:UpdateStatusText = 'Проверка релизов на GitHub…'
        $script:UpdateStatusTone = 'accent'
        Update-UpdateUi
    }
    $ps = [powershell]::Create()
    [void]$ps.AddScript($UpdateCheckScript).AddArgument($script:UpdateRepo).AddArgument($script:AppVersion)
    $script:UpdatePS = $ps
    $script:UpdateAsync = $ps.BeginInvoke()
    if ($Manual) { Update-UpdateUi }
}

function Apply-UpdateCheck($res) {
    $manual = $script:UpdateManual
    $script:UpdateManual = $false
    $r = @($res)[0]
    if (-not $r -or -not $r.Ok) {
        $err = if ($r -and $r.Error) { [string]$r.Error } else { 'нет ответа от GitHub' }
        if ($manual) {
            $script:UpdateStatusText = "Ошибка проверки: $err"
            $script:UpdateStatusTone = 'err'
        }
        Update-UpdateUi
        return
    }
    $script:UpdateCheckAt = (Get-Date).ToUniversalTime()
    Save-Cache
    if ($r.NoRelease) {
        $script:UpdateInfo = $null
        if ($manual) {
            $script:UpdateStatusText = 'Опубликованных релизов пока нет'
            $script:UpdateStatusTone = 'muted'
        }
        Update-UpdateUi
        return
    }
    $cmp = Compare-AppVersion $r.Tag $script:AppVersion
    if ($cmp -gt 0) {
        $script:UpdateInfo = $r
        if ($manual) { $script:UpdateDismissed = '' }
        $script:UpdateStatusText = "Доступна версия $($r.Tag)"
        $script:UpdateStatusTone = 'accent'
    } else {
        $script:UpdateInfo = $null
        $script:UpdateStatusText = "Установлена актуальная версия (v$($script:AppVersion))"
        $script:UpdateStatusTone = 'ok'
    }
    Update-UpdateUi
}

function Show-UpdateModal {
    if (-not $script:UpdateInfo) { return }
    $u = $script:UpdateInfo
    $UpdateModalTitle.Text = if ($u.Name -and $u.Name -ne $u.Tag) { $u.Name } else { "Обновление $($u.Tag)" }
    $UpdateModalVer.Text = "v$($script:AppVersion) → $($u.Tag)"
    $notes = ([string]$u.Body).Trim()
    if (-not $notes) { $notes = "Вышел новый релиз $($u.Tag) на GitHub.`nНажмите «Установить», чтобы автоматически обновить файлы MultiGravity и перезапустить окно." }
    $UpdateModalNotes.Text = $notes
    $UpdateModalStatus.Visibility = 'Collapsed'
    $UpdateInstall.IsEnabled = (-not $script:UpdateApplying)
    $UpdateInstall.Content = if ($script:UpdateApplying) { 'Обновление…' } else { 'Установить' }
    $UpdateCancel.IsEnabled = (-not $script:UpdateApplying)
    $UpdateOverlay.Visibility = 'Visible'
}

function Start-ApplyUpdate {
    if ($script:UpdateApplying -or -not $script:UpdateInfo) { return }
    $u = $script:UpdateInfo
    $script:UpdateApplying = $true
    $UpdateInstall.IsEnabled = $false
    $UpdateInstall.Content = 'Обновление…'
    $UpdateCancel.IsEnabled = $false
    $UpdateModalStatus.Foreground = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($script:Theme.Accent))
    $UpdateModalStatus.Text = "Скачивание и установка $($u.Tag)…"
    $UpdateModalStatus.Visibility = 'Visible'
    Update-UpdateUi

    $ps = [powershell]::Create()
    [void]$ps.AddScript($UpdateApplyScript).AddArgument($PSScriptRoot).AddArgument($u.Tag).AddArgument($u.ZipUrl).AddArgument($script:AppVersion).AddArgument($script:TempDir)
    $script:UpdateApplyPS = $ps
    $script:UpdateApplyAsync = $ps.BeginInvoke()
}

function Restart-Launcher {
    Save-Cache
    if ($script:Mutex) {
        try { $script:Mutex.ReleaseMutex() } catch {}
        try { $script:Mutex.Dispose() } catch {}
        $script:Mutex = $null
    }
    $target = Join-Path $PSScriptRoot 'launcher.ps1'
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File `"$target`" -Restart"
    $psi.WorkingDirectory = $PSScriptRoot
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    [void][System.Diagnostics.Process]::Start($psi)
    $Window.Close()
}

function Complete-ApplyUpdate($res) {
    $script:UpdateApplying = $false
    $r = @($res)[0]
    if ($r -and $r.Ok) {
        $UpdateModalStatus.Foreground = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#22BC88'))
        $UpdateModalStatus.Text = "Готово! Перезапускаем MultiGravity $($r.Tag)…"
        Restart-Launcher
        return
    }
    $err = if ($r -and $r.Error) { [string]$r.Error } else { 'неизвестная ошибка обновления' }
    $UpdateModalStatus.Foreground = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#E08161'))
    $UpdateModalStatus.Text = $err
    $UpdateModalStatus.Visibility = 'Visible'
    $UpdateInstall.IsEnabled = $true
    $UpdateInstall.Content = 'Повторить'
    $UpdateCancel.IsEnabled = $true
    Update-UpdateUi
}

function Render-HubThemePicker {
    if (-not $AppThemesPanel) { return }
    $AppThemesPanel.Children.Clear()
    $cur = (Resolve-HubTheme $script:AppSettingsDraftAccent).Accent
    $isPreset = $false
    foreach ($pr in $HubThemePresets) {
        $pHex = ([string]$pr.Hex).ToUpperInvariant()
        $isSel = ($cur -eq $pHex)
        if ($isSel) { $isPreset = $true }
        $pt = Resolve-HubTheme $pHex
        $bg = if ($isSel) { $pt.Tint } else { '#181816' }
        $br = if ($isSel) { $pHex } else { '#292927' }
        $fg = if ($isSel) { '#FFFFFF' } else { '#A2A19C' }
        $pill = [Windows.Markup.XamlReader]::Parse(@"
<Border xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        CornerRadius="7" Background="$bg" BorderBrush="$br" BorderThickness="1" Padding="8,5" Margin="0,0,6,6" Cursor="Hand" ToolTip="$(Esc $pr.Name) ($pHex)">
  <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
    <Ellipse Width="9" Height="9" Fill="$pHex" Margin="0,0,6,0" VerticalAlignment="Center"/>
    <TextBlock Text="$(Esc $pr.Name)" FontSize="11.5" Foreground="$fg" VerticalAlignment="Center"/>
  </StackPanel>
</Border>
"@)
        $pill.Tag = $pHex
        $pill.Add_MouseLeftButtonUp({
            param($s, $e)
            $script:AppSettingsDraftAccent = [string]$s.Tag
            Apply-HubTheme $script:AppSettingsDraftAccent -Rerender
            Render-HubThemePicker
            $e.Handled = $true
        })
        [void]$AppThemesPanel.Children.Add($pill)
    }
    $cIsSel = (-not $isPreset)
    $ct = Resolve-HubTheme $cur
    $cBg = if ($cIsSel) { $ct.Tint } else { '#181816' }
    $cBr = if ($cIsSel) { $cur } else { '#292927' }
    $cFg = if ($cIsSel) { '#FFFFFF' } else { '#D7D4CD' }
    $cDot = if ($cIsSel) { "<Ellipse Width=`"9`" Height=`"9`" Fill=`"$cur`" Margin=`"0,0,6,0`" VerticalAlignment=`"Center`"/>" } else { "<TextBlock Text=`"&#xE790;`" FontFamily=`"Segoe Fluent Icons, Segoe MDL2 Assets`" FontSize=`"10.5`" Foreground=`"#A2A19C`" Margin=`"0,0,5,0`" VerticalAlignment=`"Center`"/>" }
    $customPill = [Windows.Markup.XamlReader]::Parse(@"
<Border xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        CornerRadius="7" Background="$cBg" BorderBrush="$cBr" BorderThickness="1" Padding="8,5" Margin="0,0,6,6" Cursor="Hand" ToolTip="Выбрать свой основной цвет">
  <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
    $cDot
    <TextBlock Text="Свой…" FontSize="11.5" Foreground="$cFg" VerticalAlignment="Center"/>
  </StackPanel>
</Border>
"@)
    $customPill.Add_MouseLeftButtonUp({
        param($s, $e)
        $picked = Select-ColorDialog $script:AppSettingsDraftAccent
        if ($picked) {
            $script:AppSettingsDraftAccent = $picked
            Apply-HubTheme $script:AppSettingsDraftAccent -Rerender
            Render-HubThemePicker
        }
        $e.Handled = $true
    })
    [void]$AppThemesPanel.Children.Add($customPill)
}

function Show-AppSettings {
    $AppSvcGemini.IsChecked = (Test-ServiceEnabled 'gemini')
    $AppSvcCodex.IsChecked = (Test-ServiceEnabled 'codex')
    $AppAutoUpdate.IsChecked = [bool]$script:AutoCheckUpdates
    $script:AppSettingsDraftAccent = $script:HubAccent
    Render-HubThemePicker
    Update-AppSettingsState
    Update-UpdateUi
    $AppSettingsOverlay.Visibility = 'Visible'
}

function Cancel-AppSettings {
    $AppSettingsOverlay.Visibility = 'Collapsed'
    if ($script:AppSettingsDraftAccent -ne $script:HubAccent) {
        $script:AppSettingsDraftAccent = $script:HubAccent
        Apply-HubTheme $script:HubAccent -Rerender
    }
}

function Save-AppSettings {
    $next = @()
    if ($AppSvcGemini.IsChecked) { $next += 'gemini' }
    if ($AppSvcCodex.IsChecked) { $next += 'codex' }
    if (-not $next.Count) { Update-AppSettingsState; return }

    $prev = ($script:EnabledServices -join ',')
    $prevAuto = [bool]$script:AutoCheckUpdates
    $prevAccent = [string]$script:HubAccent
    $script:EnabledServices = $next
    $script:AutoCheckUpdates = [bool]$AppAutoUpdate.IsChecked
    $script:HubAccent = (Resolve-HubTheme $script:AppSettingsDraftAccent).Accent
    $AppSettingsOverlay.Visibility = 'Collapsed'

    if ($prevAccent -ne $script:HubAccent) { Apply-HubTheme $script:HubAccent -Rerender }

    if ($prev -ne ($next -join ',')) {
        $script:StatsData.Remove('__all__')
        if (Test-ServiceEnabled 'gemini') { $SvcGemini.IsChecked = $true } else { $SvcGemini.IsChecked = $false }
        if (Test-ServiceEnabled 'codex') { $SvcCodex.IsChecked = $true } else { $SvcCodex.IsChecked = $false }
        Apply-EnabledServices -NoSave
        Save-Cache
        if (Test-ServiceEnabled 'gemini') { Start-QuotaQuery }
        if (Test-ServiceEnabled 'codex') { Load-CodexEnvs; Seed-CodexLocalLimits; Start-CodexQuotaQuery }
    } else {
        if ($prevAuto -ne $script:AutoCheckUpdates -or $prevAccent -ne $script:HubAccent) { Save-Cache }
        Apply-EnabledServices -NoSave
    }
}

function Set-Provider([string]$prov, [switch]$NoSave) {
    if ($prov -ne 'gemini' -and $prov -ne 'codex') { $prov = 'gemini' }
    if (-not (Test-ServiceEnabled $prov)) {
        $prov = if (Test-ServiceEnabled 'gemini') { 'gemini' } else { 'codex' }
    }
    $script:Provider = $prov
    if ($prov -eq 'codex') {
        $TabCodex.IsChecked = $true
        $BtnNewText.Text = 'Подключить / новый'
        $BtnDoctor.Visibility = 'Collapsed'
        $BtnFolder.ToolTip = 'Папка профилей Codex'
        Load-CodexEnvs
        Seed-CodexLocalLimits
        if (((Get-Date) - $script:CodexQuotaAt).TotalSeconds -gt 20) { Start-CodexQuotaQuery }
    } else {
        $TabGemini.IsChecked = $true
        $BtnNewText.Text = 'Новый аккаунт'
        $BtnDoctor.Visibility = 'Visible'
        $BtnFolder.ToolTip = 'Папка профилей'
        Load-Profiles
    }
    if (-not $NoSave) { Save-Cache }
    $script:LastSig = ''
    Render
}

function Test-HeaderInteractive($src) {
    $cur = $src
    while ($cur -and $cur -ne $Header) {
        if ($cur -is [Windows.Controls.Primitives.ButtonBase]) { return $true }
        if ($cur -is [Windows.FrameworkElement] -and $cur.Name -eq 'ProviderSwitch') { return $true }
        if ($cur -is [Windows.Media.Visual] -or $cur -is [Windows.Media.Media3D.Visual3D]) {
            $cur = [Windows.Media.VisualTreeHelper]::GetParent($cur)
        } else {
            $cur = [Windows.LogicalTreeHelper]::GetParent($cur)
        }
    }
    return $false
}

function Show-Create {
    $NewName.Text = ''
    $NewDesc.Text = ''
    $NewError.Visibility = 'Collapsed'
    $ModeClean.IsChecked = $true
    $NewLaunch.IsChecked = $true
    $NewOk.IsEnabled = $true; $NewOk.Content = 'Создать'
    $ClonePanel.Children.Clear()
    $first = $true
    foreach ($p in $script:Profiles) {
        $rb = New-Object Windows.Controls.RadioButton
        $rb.Style = $Window.FindResource('Chip')
        $rb.GroupName = 'clone'
        $rb.Content = $p.Name
        $rb.Tag = $p.Name
        if ($first) { $rb.IsChecked = $true; $first = $false }
        [void]$ClonePanel.Children.Add($rb)
    }
    $ModeClone.IsEnabled = $script:Profiles.Count -gt 0
    $ClonePanel.Visibility = 'Collapsed'
    $CreateOverlay.Visibility = 'Visible'
    [void]$NewName.Focus()
}

function Submit-Create {
    $name = $NewName.Text.Trim()
    $desc = ($NewDesc.Text.Trim()) -replace '["%]', ''
    $err = $null
    if ($name -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$') { $err = 'Имя: только латиница, цифры, точка, _ и -, начинается с буквы или цифры.' }
    elseif (Test-Path (Join-Path $script:ProfilesDir $name)) { $err = "Профиль «$name» уже есть." }
    if ($err) { $NewError.Text = $err; $NewError.Visibility = 'Visible'; return }

    $pgArgs = @('create', $name, '--links', 'minimal')
    if ($desc) { $pgArgs += @('-d', $desc) }
    if ($ModeInherit.IsChecked) { $pgArgs += '-i' }
    elseif ($ModeClone.IsChecked) {
        $src = $ClonePanel.Children | Where-Object { $_.IsChecked } | Select-Object -First 1
        if ($src) { $pgArgs += @('--clone-from', [string]$src.Tag) }
    }
    $launch = [bool]$NewLaunch.IsChecked
    if ($launch) { $pgArgs += '--launch' }

    $NewError.Visibility = 'Collapsed'
    $NewOk.IsEnabled = $false; $NewOk.Content = 'Создаём…'
    if (Invoke-Pgrav 'create' $name $pgArgs $launch) {
        if ($launch) { $script:Pending[$name] = @{ State = 'starting'; Since = Get-Date } }
    } else {
        $NewOk.IsEnabled = $true; $NewOk.Content = 'Создать'
    }
}

# --- окно -------------------------------------------------------------------------------
$Window = [Windows.Markup.XamlReader]::Parse($WindowXaml.Replace('__TITLE__', $WindowTitle))
foreach ($n in 'Header', 'Logo', 'Subtitle', 'ProviderBar', 'ProviderSwitch', 'TabGemini', 'TabCodex',
               'UpdateBanner', 'UpdateBannerTitle', 'UpdateBannerSub', 'UpdateBannerBtn', 'UpdateBannerClose',
               'BtnMin', 'BtnClose', 'List',
               'MainProgressWrap', 'MainProgressPill', 'MainProgressTrans',
               'BtnNew', 'BtnNewText', 'BtnDoctor', 'BtnFolder', 'BtnSettings', 'BtnSettingsDot', 'BtnRefresh',
               'BtnRefreshRing', 'BtnRefreshIcon', 'BtnRefreshScale', 'BtnRefreshRot',
               'ResizeTop', 'ResizeBottom',
               'Toast', 'ToastText', 'CreateOverlay', 'NewName', 'NewDesc', 'ModeClean', 'ModeInherit', 'ModeClone',
               'ClonePanel', 'NewLaunch', 'NewError', 'NewCancel', 'NewOk',
               'DialogOverlay', 'DialogTitle', 'DialogText', 'DialogInput', 'DialogCancel', 'DialogOk',
               'AccountOverlay', 'AccAvatarPreview', 'AccAvatarInitial', 'AccTitle', 'AccColorsPanel', 'AccTagsPanel',
               'AccTagEditor', 'AccTagEditorTitle', 'AccTagMoveLeft', 'AccTagMoveRight', 'AccTagColorsPanel',
               'AccQuickTags', 'AccBadgeInput', 'AccBadgeAdd',
               'AccQuotasSection', 'AccQuotasGemini', 'AccQuotasCodex', 'QOptG5h', 'QOptGWeek', 'QOptO5h', 'QOptOWeek', 'QOptC5h', 'QOptCWeek', 'AccCancel', 'AccSave',
               'CodexOverlay', 'CodexModeConnect', 'CodexModeCreate', 'CodexConnectFields', 'CodexPathInput', 'CodexBrowseBtn',
               'CodexDetectBox', 'CodexDetectText', 'CodexUserDataInput', 'CodexUserDataBrowseBtn', 'CodexNameInput',
               'CodexDescInput', 'CodexLaunchCheck', 'CodexError', 'CodexCancel', 'CodexOk',
               'AppSettingsOverlay', 'AppSettingsVerText', 'AppSvcGemini', 'AppSvcCodex', 'AppCodexPathBtn', 'AppSettingsHint', 'AppThemesPanel',
               'AppUpdateVerSub', 'AppAutoUpdate', 'AppUpdateStatus', 'AppOpenUpdateBtn', 'AppCheckUpdateBtn',
               'AppSettingsCancel', 'AppSettingsSave',
               'UpdateOverlay', 'UpdateModalTitle', 'UpdateModalVer', 'UpdateModalNotes', 'UpdateModalStatus',
               'UpdateOpenGithub', 'UpdateCancel', 'UpdateInstall',
               'CodexAppOverlay', 'CodexAppDetectedText', 'CodexBinInput', 'CodexBinBrowse', 'CodexBinAuto', 'CodexAppCancel', 'CodexAppSave',
               'BtnStatsAll', 'BtnStopAll', 'StatsOverlay', 'StatsHeader', 'StatsBack', 'StatsTitle', 'StatsSub', 'StatsRefresh',
               'StatsRefreshRing', 'StatsRefreshIcon', 'StatsRefreshScale', 'StatsRefreshRot',
               'StatsProgressWrap', 'StatsProgressPill', 'StatsProgressTrans', 'StatsBody',
               'StatsServicesRow', 'SvcGemini', 'SvcCodex',
               'PeriodToday', 'Period7', 'Period30', 'PeriodAll') {
    Set-Variable -Name $n -Value $Window.FindName($n) -Scope Script
}

$script:AppIcon = Get-ExeIcon $script:AgyExe   # значок основного аккаунта в списке
# своя иконка для окна (её собирает install.ps1); без неё — значок Antigravity
$ownIcon = Join-Path $PSScriptRoot 'multigravity.ico'
$winIcon = if (Test-Path $ownIcon) { [Windows.Media.Imaging.BitmapFrame]::Create([Uri]$ownIcon) } else { $script:AppIcon }
if ($winIcon) { $Logo.Source = $winIcon; $Window.Icon = $winIcon }

$Header.Add_MouseLeftButtonDown({
    param($s, $e)
    if (Test-HeaderInteractive $e.OriginalSource) { return }
    try { $Window.DragMove() } catch {}
})

# Вертикальное изменение высоты окна за нижний и верхний край
$ResizeBottom.Add_DragDelta({
    param($s, $e)
    $maxH = [System.Windows.SystemParameters]::WorkArea.Height
    $newH = [math]::Max($Window.MinHeight, [math]::Min($maxH, $Window.Height + $e.VerticalChange))
    $Window.Height = $newH
})
$ResizeBottom.Add_DragCompleted({
    $script:SavedHeight = $Window.Height
    Save-Cache
})
$ResizeTop.Add_DragDelta({
    param($s, $e)
    $maxH = [System.Windows.SystemParameters]::WorkArea.Height
    $oldH = $Window.Height
    $newH = [math]::Max($Window.MinHeight, [math]::Min($maxH, $oldH - $e.VerticalChange))
    $diff = $oldH - $newH
    if ($diff -ne 0) {
        $Window.Top = $Window.Top + $diff
        $Window.Height = $newH
    }
})
$ResizeTop.Add_DragCompleted({
    $script:SavedHeight = $Window.Height
    Save-Cache
})

$TabGemini.Add_Checked({ if ($script:Provider -ne 'gemini') { Set-Provider 'gemini' } })
$TabCodex.Add_Checked({ if ($script:Provider -ne 'codex') { Set-Provider 'codex' } })

$List.Add_PreviewMouseMove({
    param($s, $e)
    $d = $script:Drag
    if (-not $d) { return }
    if ($e.LeftButton -ne 'Pressed') { End-Drag $false; return }
    $posY = $e.GetPosition($List).Y
    if (-not $d.Active) {
        if ([math]::Abs($posY - $d.StartY) -lt 6) { return }
        $children = @($List.Children)
        if ($children.Count -le 1) { $script:Drag = $null; return }
        $startIdx = $children.IndexOf($d.Card)
        if ($startIdx -lt 0) { $script:Drag = $null; return }

        $tops = @(); $heights = @(); $mids = @(); $slots = @()
        foreach ($c in $children) {
            $top = $c.TransformToAncestor($List).Transform([Windows.Point]::new(0, 0)).Y
            $h = $c.ActualHeight
            $tops += $top
            $heights += $h
            $mids += ($top + $h / 2.0)
            $slots += ($h + $c.Margin.Top + $c.Margin.Bottom)
            $c.RenderTransform = New-Object Windows.Media.TranslateTransform
        }
        $d.Active = $true
        $d.Children = $children
        $d.StartIndex = $startIdx
        $d.TargetIndex = $startIdx
        $d.Tops = $tops
        $d.Heights = $heights
        $d.Mids = $mids
        $d.Slots = $slots
        $d.MinDy = -$tops[$startIdx]
        $d.MaxDy = ($tops[-1] + $heights[-1]) - ($tops[$startIdx] + $heights[$startIdx])

        [Windows.Controls.Panel]::SetZIndex($d.Card, 100)
        $d.Card.Opacity = 0.92
        $d.Card.BorderBrush = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($script:Theme.Accent))
        $d.Card.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#292927'))
        $List.Cursor = [Windows.Input.Cursors]::SizeNS
        [void]$List.CaptureMouse()
    }

    $dy = [math]::Max($d.MinDy, [math]::Min($d.MaxDy, $posY - $d.StartY))
    $d.Card.RenderTransform.Y = $dy

    $startIdx = $d.StartIndex
    $n = $d.Children.Count
    $dragCenter = $d.Mids[$startIdx] + $dy
    $target = $startIdx
    for ($i = 0; $i -lt $n; $i++) {
        if ($i -lt $startIdx -and $dragCenter -lt $d.Mids[$i]) {
            if ($i -lt $target) { $target = $i }
        } elseif ($i -gt $startIdx -and $dragCenter -gt $d.Mids[$i]) {
            if ($i -gt $target) { $target = $i }
        }
    }
    if ($target -ne $d.TargetIndex) {
        $d.TargetIndex = $target
        $slotH = $d.Slots[$startIdx]
        $dur = [TimeSpan]::FromMilliseconds(110)
        for ($i = 0; $i -lt $n; $i++) {
            if ($i -eq $startIdx) { continue }
            $shift = 0.0
            if ($target -lt $startIdx -and $i -ge $target -and $i -lt $startIdx) { $shift = $slotH }
            elseif ($target -gt $startIdx -and $i -gt $startIdx -and $i -le $target) { $shift = -$slotH }
            $anim = New-Object Windows.Media.Animation.DoubleAnimation($shift, $dur)
            $d.Children[$i].RenderTransform.BeginAnimation([Windows.Media.TranslateTransform]::YProperty, $anim)
        }
    }
})
$List.Add_PreviewMouseLeftButtonUp({ param($s, $e) if ($script:Drag -and $script:Drag.Active) { $e.Handled = $true }; End-Drag $true })
$List.Add_LostMouseCapture({ End-Drag $false })
$BtnMin.Add_Click({ $Window.WindowState = 'Minimized' })
$BtnClose.Add_Click({ $Window.Close() })
$BtnNew.Add_Click({ if ($script:Provider -eq 'codex') { Show-CodexCreate } else { Show-Create } })
$BtnRefresh.Add_Click({
    $script:LastSig = ''
    Start-RefreshAnim 'main'
    Start-StatusQuery
    Start-QuotaQuery
    Start-CodexQuotaQuery
})
$BtnFolder.Add_Click({
    if ($script:Provider -eq 'codex') {
        $dir = if (Test-Path $script:CodexProfilesDir) { $script:CodexProfilesDir } else { Join-Path $env:USERPROFILE '.codex' }
        if (Test-Path $dir) { Start-Process explorer.exe -ArgumentList "`"$dir`"" }
        else { Show-Toast "Папка не найдена: $dir" -IsError }
    } elseif (Test-Path $script:ProfilesDir) {
        Start-Process explorer.exe -ArgumentList "`"$($script:ProfilesDir)`""
    }
})
$BtnDoctor.Add_Click({
    if (Invoke-Pgrav 'doctor' '' @('doctor', '--fix')) { $BtnDoctor.IsEnabled = $false; Show-Toast 'Проверяем профили…' }
})
$BtnSettings.Add_Click({ Show-AppSettings })
$BtnStatsAll.Add_Click({ Show-Stats '__all__' })
$BtnStopAll.Add_Click({
    if ($script:Provider -eq 'codex') {
        $names = @($script:CodexRuntime | Where-Object { (Get-State $_.Id) -eq 'running' } | ForEach-Object { $_.Title })
        if (-not $names.Count) { return }
        Show-Dialog -Title 'Закрыть все сессии Codex?' -Text "Будут закрыты окна Codex: $($names -join ', ')." -OkText 'Закрыть все' -Danger -Action @{ Kind = 'closeall' }
        return
    }
    $names = @()
    if ((Get-State '__main__') -eq 'running') { $names += 'Основной' }
    $names += @($script:Profiles | Where-Object { (Get-State $_.Name) -eq 'running' } | ForEach-Object { $_.Name })
    if (-not $names.Count) { return }
    Show-Dialog -Title 'Закрыть все сессии?' -Text "Будут закрыты окна Antigravity: $($names -join ', '). Если есть несохранённые файлы, Antigravity спросит, сохранить ли их." -OkText 'Закрыть все' -Danger -Action @{ Kind = 'closeall' }
})

$StatsBack.Add_Click({ Reset-RefreshAnim 'stats' -Immediate; $StatsOverlay.Visibility = 'Collapsed' })
$StatsRefresh.Add_Click({ if ($script:StatsKey -and -not $script:StatsLoading) { Start-Stats $script:StatsKey } })
$StatsHeader.Add_MouseLeftButtonDown({ try { $Window.DragMove() } catch {} })
foreach ($chip in $PeriodToday, $Period7, $Period30, $PeriodAll) {
    $chip.Add_Checked({ param($s, $e) $script:StatsPeriod = [string]$s.Tag; if ($StatsOverlay.Visibility -eq 'Visible') { Render-Stats } })
}
foreach ($svc in $SvcGemini, $SvcCodex) {
    $svc.Add_Checked({ if ($StatsOverlay.Visibility -eq 'Visible') { Update-StatsHeaderSub; Render-Stats } })
    $svc.Add_Unchecked({ if ($StatsOverlay.Visibility -eq 'Visible') { Update-StatsHeaderSub; Render-Stats } })
}

$ModeClone.Add_Checked({ $ClonePanel.Visibility = 'Visible' })
$ModeClone.Add_Unchecked({ $ClonePanel.Visibility = 'Collapsed' })
$NewCancel.Add_Click({ $CreateOverlay.Visibility = 'Collapsed' })
$NewOk.Add_Click({ Submit-Create })
$DialogCancel.Add_Click({ $DialogOverlay.Visibility = 'Collapsed'; $script:DialogAction = $null })
$DialogOk.Add_Click({ Confirm-Dialog })
$AccCancel.Add_Click({
    if ($script:TagDrag) { End-TagDrag $false }
    $AccountOverlay.Visibility = 'Collapsed'
    $script:SettingsTarget = $null
    $script:SettingsTags = @()
    $script:SettingsBadgeColors = @{}
    $script:SettingsSelectedTag = ''
    $script:SettingsColor = ''
})
$AccSave.Add_Click({ Save-AccountSettings })
$AccBadgeAdd.Add_Click({ Add-DraftTag $AccBadgeInput.Text })
$AccTagMoveLeft.Add_Click({ Move-DraftTag -1 })
$AccTagMoveRight.Add_Click({ Move-DraftTag 1 })

$AccTagsPanel.Add_PreviewMouseMove({
    param($s, $e)
    $d = $script:TagDrag
    if (-not $d) { return }
    if ($e.LeftButton -ne 'Pressed') { End-TagDrag $false; return }
    $pos = $e.GetPosition($AccTagsPanel)
    if (-not $d.Active) {
        $dist = [math]::Sqrt([math]::Pow($pos.X - $d.StartPos.X, 2) + [math]::Pow($pos.Y - $d.StartPos.Y, 2))
        if ($dist -lt 5) { return }
        $children = @($AccTagsPanel.Children)
        if ($children.Count -le 1) { return }
        $startIdx = $children.IndexOf($d.Chip)
        if ($startIdx -lt 0) { $script:TagDrag = $null; return }

        $lefts = @(); $tops = @(); $widths = @(); $heights = @(); $midXs = @(); $midYs = @(); $slots = @()
        foreach ($c in $children) {
            $pt = $c.TransformToAncestor($AccTagsPanel).Transform([Windows.Point]::new(0, 0))
            $w = $c.ActualWidth
            $h = $c.ActualHeight
            $lefts += $pt.X
            $tops += $pt.Y
            $widths += $w
            $heights += $h
            $midXs += ($pt.X + $w / 2.0)
            $midYs += ($pt.Y + $h / 2.0)
            $slots += ($w + $c.Margin.Left + $c.Margin.Right)
            $c.RenderTransform = New-Object Windows.Media.TranslateTransform
        }
        $rowBuckets = @($tops | ForEach-Object { [math]::Round($_ / 6.0) } | Select-Object -Unique)
        $d.Active = $true
        $d.Children = $children
        $d.StartIndex = $startIdx
        $d.TargetIndex = $startIdx
        $d.Lefts = $lefts
        $d.Tops = $tops
        $d.Widths = $widths
        $d.Heights = $heights
        $d.MidXs = $midXs
        $d.MidYs = $midYs
        $d.Slots = $slots
        $d.SingleRow = ($rowBuckets.Count -le 1)
        $d.MinDx = -$lefts[$startIdx]
        $d.MaxDx = [math]::Max(0.0, ($AccTagsPanel.ActualWidth - $widths[$startIdx]) - $lefts[$startIdx])

        [Windows.Controls.Panel]::SetZIndex($d.Chip, 100)
        $d.Chip.Opacity = 0.92
        $d.Chip.BorderBrush = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#FFFFFF'))
        $d.Chip.BorderThickness = New-Object Windows.Thickness(1.5)
        $AccTagsPanel.Cursor = [Windows.Input.Cursors]::SizeAll
        [void]$AccTagsPanel.CaptureMouse()
    }

    $dx = $pos.X - $d.StartPos.X
    $dy = $pos.Y - $d.StartPos.Y
    if ($d.SingleRow) {
        $dx = [math]::Max($d.MinDx, [math]::Min($d.MaxDx, $dx))
        $d.Chip.RenderTransform.X = $dx
        $d.Chip.RenderTransform.Y = [math]::Max(-5.0, [math]::Min(5.0, $dy * 0.2))
    } else {
        $d.Chip.RenderTransform.X = $dx
        $d.Chip.RenderTransform.Y = $dy
    }

    $startIdx = $d.StartIndex
    $n = $d.Children.Count
    $dragX = $d.MidXs[$startIdx] + $dx
    $dragY = $d.MidYs[$startIdx] + $dy
    $target = $startIdx
    if ($d.SingleRow) {
        for ($i = 0; $i -lt $n; $i++) {
            if ($i -lt $startIdx -and $dragX -lt $d.MidXs[$i]) {
                if ($i -lt $target) { $target = $i }
            } elseif ($i -gt $startIdx -and $dragX -gt $d.MidXs[$i]) {
                if ($i -gt $target) { $target = $i }
            }
        }
    } else {
        $bestScore = [double]::PositiveInfinity
        for ($i = 0; $i -lt $n; $i++) {
            $score = [math]::Abs($dragY - $d.MidYs[$i]) * 4.0 + [math]::Abs($dragX - $d.MidXs[$i])
            if ($score -lt $bestScore) { $bestScore = $score; $target = $i }
        }
    }

    if ($target -ne $d.TargetIndex) {
        $d.TargetIndex = $target
        if ($d.SingleRow) {
            $slotW = $d.Slots[$startIdx]
            $dur = [TimeSpan]::FromMilliseconds(100)
            for ($i = 0; $i -lt $n; $i++) {
                if ($i -eq $startIdx) { continue }
                $shift = 0.0
                if ($target -lt $startIdx -and $i -ge $target -and $i -lt $startIdx) { $shift = $slotW }
                elseif ($target -gt $startIdx -and $i -gt $startIdx -and $i -le $target) { $shift = -$slotW }
                $anim = New-Object Windows.Media.Animation.DoubleAnimation($shift, $dur)
                $d.Children[$i].RenderTransform.BeginAnimation([Windows.Media.TranslateTransform]::XProperty, $anim)
            }
        } else {
            for ($i = 0; $i -lt $n; $i++) {
                if ($i -eq $startIdx) { continue }
                $d.Children[$i].Opacity = if ($i -eq $target) { 0.45 } else { 1.0 }
            }
        }
    }
})
$AccTagsPanel.Add_PreviewMouseLeftButtonUp({
    param($s, $e)
    $d = $script:TagDrag
    if (-not $d) { return }
    if ($d.Active) {
        $e.Handled = $true
        End-TagDrag $true
    } else {
        $clickedTag = [string]$d.Tag
        $script:TagDrag = $null
        if ($clickedTag -and ($script:SettingsTags -contains $clickedTag)) {
            $script:SettingsSelectedTag = if ($script:SettingsSelectedTag -eq $clickedTag) { '' } else { $clickedTag }
            Render-AccountTags
        }
    }
})
$AccTagsPanel.Add_LostMouseCapture({ End-TagDrag $false })

$CodexModeConnect.Add_Checked({
    $CodexConnectFields.Visibility = 'Visible'
    $CodexOk.Content = 'Подключить'
    $CodexLaunchCheck.IsChecked = $false
    $CodexError.Visibility = 'Collapsed'
})
$CodexModeCreate.Add_Checked({
    $CodexConnectFields.Visibility = 'Collapsed'
    $CodexOk.Content = 'Создать'
    $CodexLaunchCheck.IsChecked = $true
    $CodexError.Visibility = 'Collapsed'
})
$CodexPathInput.Add_TextChanged({ Update-CodexDetect })
$CodexBrowseBtn.Add_Click({
    $sel = Select-FolderDialog 'Выберите папку окружения Codex (CODEX_HOME или папку с auth.json)' $CodexPathInput.Text
    if ($sel) { $CodexPathInput.Text = $sel }
})
$CodexUserDataBrowseBtn.Add_Click({
    $sel = Select-FolderDialog 'Выберите папку данных окна Codex (--user-data-dir)' $CodexUserDataInput.Text
    if ($sel) { $CodexUserDataInput.Text = $sel }
})
$CodexCancel.Add_Click({ $CodexOverlay.Visibility = 'Collapsed' })
$CodexOk.Add_Click({ Submit-CodexCreate })

$CodexBinBrowse.Add_Click({
    $sel = Select-ExeDialog 'Выберите исполняемый файл Codex Desktop' $CodexBinInput.Text
    if ($sel) { $CodexBinInput.Text = $sel }
})
$CodexBinAuto.Add_Click({ $CodexBinInput.Text = '' })
$CodexAppCancel.Add_Click({ $CodexAppOverlay.Visibility = 'Collapsed' })
$CodexAppSave.Add_Click({ Save-CodexAppSettings })

$AppSvcGemini.Add_Checked({ Update-AppSettingsState })
$AppSvcGemini.Add_Unchecked({ Update-AppSettingsState })
$AppSvcCodex.Add_Checked({ Update-AppSettingsState })
$AppSvcCodex.Add_Unchecked({ Update-AppSettingsState })
$AppCodexPathBtn.Add_Click({ Show-CodexAppSettings })
$AppCheckUpdateBtn.Add_Click({ Start-UpdateCheck -Manual })
$AppOpenUpdateBtn.Add_Click({ $AppSettingsOverlay.Visibility = 'Collapsed'; Show-UpdateModal })
$AppSettingsCancel.Add_Click({ Cancel-AppSettings })
$AppSettingsSave.Add_Click({ Save-AppSettings })

$UpdateBannerBtn.Add_Click({ Show-UpdateModal })
$UpdateBannerClose.Add_Click({
    if ($script:UpdateInfo) { $script:UpdateDismissed = [string]$script:UpdateInfo.Tag }
    Update-UpdateUi
})
$UpdateOpenGithub.Add_Click({
    $url = if ($script:UpdateInfo -and $script:UpdateInfo.HtmlUrl) { [string]$script:UpdateInfo.HtmlUrl } else { "https://github.com/$($script:UpdateRepo)/releases" }
    try { Start-Process $url } catch {}
})
$UpdateCancel.Add_Click({ if (-not $script:UpdateApplying) { $UpdateOverlay.Visibility = 'Collapsed' } })
$UpdateInstall.Add_Click({ Start-ApplyUpdate })

$Window.Add_PreviewKeyDown({
    param($s, $e)
    if ($e.Key -eq 'Escape') {
        if ($script:Drag -and $script:Drag.Active) { End-Drag $false; $e.Handled = $true }
        elseif ($script:TagDrag -and $script:TagDrag.Active) { End-TagDrag $false; $e.Handled = $true }
        elseif ($DialogOverlay.Visibility -eq 'Visible') { $DialogOverlay.Visibility = 'Collapsed'; $e.Handled = $true }
        elseif ($UpdateOverlay.Visibility -eq 'Visible') { if (-not $script:UpdateApplying) { $UpdateOverlay.Visibility = 'Collapsed' }; $e.Handled = $true }
        elseif ($CodexAppOverlay.Visibility -eq 'Visible') { $CodexAppOverlay.Visibility = 'Collapsed'; $e.Handled = $true }
        elseif ($AppSettingsOverlay.Visibility -eq 'Visible') { Cancel-AppSettings; $e.Handled = $true }
        elseif ($CodexOverlay.Visibility -eq 'Visible') { $CodexOverlay.Visibility = 'Collapsed'; $e.Handled = $true }
        elseif ($AccountOverlay.Visibility -eq 'Visible') { $AccountOverlay.Visibility = 'Collapsed'; $script:SettingsTarget = $null; $script:SettingsTags = @(); $script:SettingsBadgeColors = @{}; $script:SettingsSelectedTag = ''; $script:SettingsColor = ''; $e.Handled = $true }
        elseif ($CreateOverlay.Visibility -eq 'Visible') { $CreateOverlay.Visibility = 'Collapsed'; $e.Handled = $true }
        elseif ($StatsOverlay.Visibility -eq 'Visible') { Reset-RefreshAnim 'stats' -Immediate; $StatsOverlay.Visibility = 'Collapsed'; $e.Handled = $true }
    } elseif ($e.Key -eq 'Return') {
        if ($DialogOverlay.Visibility -eq 'Visible') { Confirm-Dialog; $e.Handled = $true }
        elseif ($UpdateOverlay.Visibility -eq 'Visible') { if ($UpdateInstall.IsEnabled) { Start-ApplyUpdate }; $e.Handled = $true }
        elseif ($CodexAppOverlay.Visibility -eq 'Visible') { Save-CodexAppSettings; $e.Handled = $true }
        elseif ($AppSettingsOverlay.Visibility -eq 'Visible' -and $AppSettingsSave.IsEnabled) { Save-AppSettings; $e.Handled = $true }
        elseif ($CodexOverlay.Visibility -eq 'Visible') { Submit-CodexCreate; $e.Handled = $true }
        elseif ($AccountOverlay.Visibility -eq 'Visible') {
            if ($AccBadgeInput.IsKeyboardFocused -and $AccBadgeInput.Text.Trim()) { Add-DraftTag $AccBadgeInput.Text }
            else { Save-AccountSettings }
            $e.Handled = $true
        }
        elseif ($CreateOverlay.Visibility -eq 'Visible' -and $NewOk.IsEnabled) { Submit-Create; $e.Handled = $true }
    } elseif ($e.Key -eq 'N' -and [Windows.Input.Keyboard]::Modifiers -eq 'Control') {
        if ($DialogOverlay.Visibility -ne 'Visible' -and $AccountOverlay.Visibility -ne 'Visible' -and $CodexAppOverlay.Visibility -ne 'Visible' -and $AppSettingsOverlay.Visibility -ne 'Visible' -and $UpdateOverlay.Visibility -ne 'Visible') {
            if ($script:Provider -eq 'codex') { Show-CodexCreate } else { Show-Create }
            $e.Handled = $true
        }
    } elseif ($e.Key -eq 'D1' -and [Windows.Input.Keyboard]::Modifiers -eq 'Control') {
        if (Test-ServiceEnabled 'gemini') { Set-Provider 'gemini'; $e.Handled = $true }
    } elseif ($e.Key -eq 'D2' -and [Windows.Input.Keyboard]::Modifiers -eq 'Control') {
        if (Test-ServiceEnabled 'codex') { Set-Provider 'codex'; $e.Handled = $true }
    }
})

$Window.Add_Activated({
    if ($Snapshot) { return }
    Start-StatusQuery
    if (((Get-Date) - $script:QuotaAt).TotalSeconds -gt 20) { Start-QuotaQuery }
    if (((Get-Date) - $script:CodexQuotaAt).TotalSeconds -gt 45) { Start-CodexQuotaQuery }
})

$Timer = New-Object Windows.Threading.DispatcherTimer
$Timer.Interval = [TimeSpan]::FromMilliseconds(300)
$Timer.Add_Tick({
    for ($i = $script:Jobs.Count - 1; $i -ge 0; $i--) {
        $j = $script:Jobs[$i]
        if ($j.Proc.HasExited) { $script:Jobs.RemoveAt($i); Complete-Job $j }
    }
    if ($script:StatusAsync -and $script:StatusAsync.IsCompleted) {
        $res = @()
        try { $res = $script:StatusPS.EndInvoke($script:StatusAsync) } catch {}
        $script:StatusPS.Dispose()
        $script:StatusPS = $null; $script:StatusAsync = $null
        Apply-Status $res
    }
    if ($script:QuotaAsync -and $script:QuotaAsync.IsCompleted) {
        $res = @()
        try { $res = $script:QuotaPS.EndInvoke($script:QuotaAsync) } catch {}
        $script:QuotaPS.Dispose()
        $script:QuotaPS = $null; $script:QuotaAsync = $null
        Apply-Quota $res
    }
    if ($script:CodexQuotaAsync -and $script:CodexQuotaAsync.IsCompleted) {
        $res = @()
        try { $res = $script:CodexQuotaPS.EndInvoke($script:CodexQuotaAsync) } catch {}
        $script:CodexQuotaPS.Dispose()
        $script:CodexQuotaPS = $null; $script:CodexQuotaAsync = $null
        Apply-CodexQuota $res
    }
    if ($script:UpdateAsync -and $script:UpdateAsync.IsCompleted) {
        $res = @()
        try { $res = $script:UpdatePS.EndInvoke($script:UpdateAsync) } catch {}
        $script:UpdatePS.Dispose()
        $script:UpdatePS = $null; $script:UpdateAsync = $null
        Apply-UpdateCheck $res
    }
    if ($script:UpdateApplyAsync -and $script:UpdateApplyAsync.IsCompleted) {
        $res = @()
        try { $res = $script:UpdateApplyPS.EndInvoke($script:UpdateApplyAsync) } catch {}
        $script:UpdateApplyPS.Dispose()
        $script:UpdateApplyPS = $null; $script:UpdateApplyAsync = $null
        Complete-ApplyUpdate $res
    }
    $script:Tick++
    $every = if ($script:Pending.Count -gt 0) { 4 } else { 15 }
    if ($script:Tick % $every -eq 0) { Start-StatusQuery }
    # лимиты: раз в минуту для запущенных аккаунтов; пока сервер только стартует, повторяем каждые 8 с
    if ($script:Tick % 10 -eq 0 -and ((Get-Date) - $script:QuotaAt).TotalSeconds -gt 8 -and (Test-QuotaStale)) { Start-QuotaQuery }
    if ($script:Tick % 30 -eq 0 -and ((Get-Date) - $script:CodexQuotaAt).TotalSeconds -gt 20 -and (Test-CodexQuotaStale)) { Start-CodexQuotaQuery }
    # раз в минуту перерисовываем «осталось N мин»
    if ($script:Tick % 200 -eq 0) { Render }
    if ($script:ToastUntil -and (Get-Date) -gt $script:ToastUntil) { $Toast.Visibility = 'Collapsed'; $script:ToastUntil = $null }
    Update-RefreshAnimations
})

$Window.Add_Closed({
    $Timer.Stop()
    Get-ChildItem $script:TempDir -Filter *.log -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    if ($script:Mutex) { try { $script:Mutex.ReleaseMutex() } catch {} }
})

# первый статус синхронно, чтобы окно открылось уже с актуальными точками
Load-Cache
Apply-HubTheme $script:HubAccent
if (-not $Snapshot -and $script:SavedHeight -ge $Window.MinHeight) {
    $maxH = [System.Windows.SystemParameters]::WorkArea.Height
    $Window.Height = [math]::Min($maxH, $script:SavedHeight)
}
Apply-EnabledServices -NoSave
Set-Provider $script:Provider -NoSave
Apply-Status (& $StatusScript)
Seed-CodexLocalLimits
Update-UpdateUi
Render

if ($Snapshot) {
    # режим проверки: отрисовать окно в PNG и выйти
    if ($SnapshotView -notlike 'demo-*') {
        Start-QuotaQuery
        Start-CodexQuotaQuery
        if ($script:QuotaAsync) {
            while (-not $script:QuotaAsync.IsCompleted) { Start-Sleep -Milliseconds 100 }
            Apply-Quota ($script:QuotaPS.EndInvoke($script:QuotaAsync))
            $script:QuotaPS.Dispose(); $script:QuotaPS = $null; $script:QuotaAsync = $null
        }
        if ($script:CodexQuotaAsync) {
            while (-not $script:CodexQuotaAsync.IsCompleted) { Start-Sleep -Milliseconds 100 }
            Apply-CodexQuota ($script:CodexQuotaPS.EndInvoke($script:CodexQuotaAsync))
            $script:CodexQuotaPS.Dispose(); $script:CodexQuotaPS = $null; $script:CodexQuotaAsync = $null
        }
    }
    if ($SnapshotView -like 'demo-*') {
        $nowUtc = (Get-Date).ToUniversalTime()
        $script:EnabledServices = @('gemini', 'codex')
        $script:Profiles = @(
            [pscustomobject]@{ Name = 'work';  Desc = 'Работа'; Email = 'work.account@example.com';  Dir = 'C:\demo\work';  Needle = 'work';  HasToken = $true }
            [pscustomobject]@{ Name = 'study'; Desc = '';       Email = 'study.account@example.com'; Dir = 'C:\demo\study'; Needle = 'study'; HasToken = $true }
        )
        $script:Order = @('__main__', 'work', 'study')
        $script:Running = @{}
        $script:MainPids = @(1001)
        $script:LsByKey = @{ '__main__' = @{ Pid = 1001; Csrf = '' } }
        $script:CodexRuntime = @(
            [pscustomobject]@{ Id = 'codex:__main__'; Name = '__main__'; Title = 'Alex'; Desc = '';        Email = 'dev.account@example.com';  Plan = 'Plus'; CodexHome = 'C:\demo\codex-main'; UserDataDir = ''; Linked = $false; IsMain = $true;  HasAuth = $true; Missing = $false; Needle = '' }
            [pscustomobject]@{ Id = 'codex:work';     Name = 'work';     Title = 'work'; Desc = 'Команда'; Email = 'team.account@example.com'; Plan = 'Pro';  CodexHome = 'C:\demo\codex-work'; UserDataDir = ''; Linked = $true;  IsMain = $false; HasAuth = $true; Missing = $false; Needle = 'codex-work' }
        )
        $script:CodexOrder = @('codex:__main__', 'codex:work')
        $script:CodexMainPids = @(2001)
        $script:CodexRunning = @{}
        $script:CodexQuotaLive = @{ 'codex:__main__' = $true; 'codex:work' = $true }
        $script:Colors = @{ '__main__' = '#5AA9FA'; 'work' = '#EABA34'; 'study' = '#8E59C5'; 'codex:__main__' = '#22BC88'; 'codex:work' = '#ACB1F3' }
        $script:Badges = @{
            '__main__'       = [object[]]@('Personal')
            'work'           = [object[]]@('Work', 'Team')
            'study'          = [object[]]@('Lab')
            'codex:__main__' = [object[]]@('Personal')
            'codex:work'     = [object[]]@('Work')
        }
        $script:BadgeColors = @{ 'Personal' = '#22BC88'; 'Work' = '#EABA34'; 'Team' = '#ACB1F3'; 'Lab' = '#8E59C5' }
        $script:QuotaPrefs = @{
            '__main__'       = [object[]]@('gemini-5h', 'gemini-weekly')
            'work'           = [object[]]@('gemini-5h', '3p-5h')
            'study'          = [object[]]@('gemini-5h', 'gemini-weekly')
            'codex:__main__' = [object[]]@('codex-5h', 'codex-weekly')
            'codex:work'     = [object[]]@('codex-5h', 'codex-weekly')
        }
        $script:Info = @{
            '__main__' = [pscustomobject]@{
                Email = 'main.account@example.com'; Name = 'Alex'; Plan = 'Pro'; At = $nowUtc.ToString('o')
                Groups = @(
                    [pscustomobject]@{ Id = 'gemini-5h';     Label = 'Google · 5 ч';     Families = 'Gemini'; Fraction = 0.86; Reset = $nowUtc.AddHours(3).AddMinutes(42).ToString('o') }
                    [pscustomobject]@{ Id = 'gemini-weekly'; Label = 'Google · нед.';    Families = 'Gemini'; Fraction = 0.64; Reset = $nowUtc.AddDays(3).AddHours(11).ToString('o') }
                    [pscustomobject]@{ Id = '3p-5h';         Label = 'Не-Google · 5 ч';  Families = 'Claude'; Fraction = 0.92; Reset = $nowUtc.AddHours(4).AddMinutes(10).ToString('o') }
                )
            }
            'work' = [pscustomobject]@{
                Email = 'work.account@example.com'; Name = 'work'; Plan = 'Pro'; At = $nowUtc.ToString('o')
                Groups = @(
                    [pscustomobject]@{ Id = 'gemini-5h';     Label = 'Google · 5 ч';     Families = 'Gemini'; Fraction = 0.42; Reset = $nowUtc.AddHours(1).AddMinutes(55).ToString('o') }
                    [pscustomobject]@{ Id = '3p-5h';         Label = 'Не-Google · 5 ч';  Families = 'Claude'; Fraction = 0.78; Reset = $nowUtc.AddHours(2).AddMinutes(20).ToString('o') }
                )
            }
            'study' = [pscustomobject]@{
                Email = 'study.account@example.com'; Name = 'study'; Plan = ''; At = $nowUtc.ToString('o')
                Groups = @(
                    [pscustomobject]@{ Id = 'gemini-5h';     Label = 'Google · 5 ч';     Families = 'Gemini'; Fraction = 1.00; Reset = '' }
                    [pscustomobject]@{ Id = 'gemini-weekly'; Label = 'Google · нед.';    Families = 'Gemini'; Fraction = 0.91; Reset = $nowUtc.AddDays(5).AddHours(6).ToString('o') }
                )
            }
            'codex:__main__' = [pscustomobject]@{
                Email = 'dev.account@example.com'; Name = 'Основной'; Plan = 'Plus'; At = $nowUtc.ToString('o')
                Groups = @(
                    [pscustomobject]@{ Id = 'codex-5h';     Label = 'Codex · 5 ч';  Families = 'Codex (GPT)'; Fraction = 0.74; Reset = $nowUtc.AddHours(2).AddMinutes(18).ToString('o') }
                    [pscustomobject]@{ Id = 'codex-weekly'; Label = 'Codex · нед.'; Families = 'Codex (GPT)'; Fraction = 0.58; Reset = $nowUtc.AddDays(4).AddHours(7).ToString('o') }
                )
            }
            'codex:work' = [pscustomobject]@{
                Email = 'team.account@example.com'; Name = 'work'; Plan = 'Pro'; At = $nowUtc.ToString('o')
                Groups = @(
                    [pscustomobject]@{ Id = 'codex-5h';     Label = 'Codex · 5 ч';  Families = 'Codex (GPT)'; Fraction = 0.92; Reset = $nowUtc.AddHours(4).AddMinutes(5).ToString('o') }
                    [pscustomobject]@{ Id = 'codex-weekly'; Label = 'Codex · нед.'; Families = 'Codex (GPT)'; Fraction = 0.81; Reset = $nowUtc.AddDays(5).AddHours(14).ToString('o') }
                )
            }
        }
        Apply-EnabledServices -NoSave
    }
    switch ($SnapshotView) {
        'demo-main' {
            $script:Provider = 'gemini'; $TabGemini.IsChecked = $true; $BtnDoctor.Visibility = 'Visible'; $BtnNewText.Text = 'Новый аккаунт'
            $script:LastSig = ''; Render
            $Window.Height = 620
        }
        'demo-codex' {
            $script:Provider = 'codex'; $TabCodex.IsChecked = $true; $BtnDoctor.Visibility = 'Collapsed'; $BtnNewText.Text = 'Подключить / новый'
            $script:LastSig = ''; Render
            $Window.Height = 520
        }
        'demo-settings' {
            $script:Provider = 'gemini'; $TabGemini.IsChecked = $true; $script:LastSig = ''; Render
            Show-AccountSettings 'work' 'Work'
            $Window.Height = 710
        }
        'demo-hub-settings' {
            $script:Provider = 'gemini'; $TabGemini.IsChecked = $true; $script:LastSig = ''; Render
            $script:UpdateStatusText = "Установлена актуальная версия (v$($script:AppVersion))"
            $script:UpdateStatusTone = 'ok'
            Show-AppSettings
            $Window.Height = 760
        }
        'demo-update' {
            $script:Provider = 'gemini'; $TabGemini.IsChecked = $true; $script:LastSig = ''; Render
            $script:UpdateInfo = [pscustomobject]@{
                Tag     = 'v1.2.0'
                Name    = 'MultiGravity v1.2.0'
                Body    = "- Поддержка автообновлений по GitHub Releases`n- Перетаскиваемые цветные ярлыки`n- Настройки отслеживаемых сервисов в хабе"
                HtmlUrl = "https://github.com/$($script:UpdateRepo)/releases"
                ZipUrl  = ''
            }
            Update-UpdateUi
            $Window.Height = 640
        }
        'demo-update-modal' {
            $script:Provider = 'gemini'; $TabGemini.IsChecked = $true; $script:LastSig = ''; Render
            $script:UpdateInfo = [pscustomobject]@{
                Tag     = 'v1.2.0'
                Name    = 'MultiGravity v1.2.0'
                Body    = "- Поддержка автообновлений по GitHub Releases`n- Перетаскиваемые цветные ярлыки и выбор цвета`n- Анимация обновления данных`n- Настройки отслеживаемых сервисов в хабе"
                HtmlUrl = "https://github.com/$($script:UpdateRepo)/releases"
                ZipUrl  = ''
            }
            Update-UpdateUi
            Show-UpdateModal
            $Window.Height = 620
        }
        'demo-stats' {
            $today = (Get-Date).Date
            $demoRows = @()
            $demoAccRows = @()
            $demoAct = @()
            $demoConvs = @(); $demoConvsG = @(); $demoConvsC = @()
            $gSeries = @(18, 0, 26, 42, 12, 55, 31, 0, 48, 64, 38, 22, 71, 53, 29, 60, 44, 82, 37, 68, 49)
            $cSeries = @(0, 14, 19, 11, 28, 16, 0, 34, 25, 41, 18, 30, 27, 46, 33, 22, 51, 36, 44, 29, 38)
            for ($i = 0; $i -lt 21; $i++) {
                $ds = $today.AddDays($i - 20).ToString('yyyy-MM-dd')
                $gv = $gSeries[$i]; $cv = $cSeries[$i]
                if ($gv -gt 0) {
                    $inG = [int64]($gv * 420000); $caG = [int64]($gv * 2850000); $ouG = [int64]($gv * 52000); $thG = [int64]($gv * 26000)
                    $demoRows += [pscustomobject]@{ d = $ds; p = 'gemini'; m = 'gemini-3.8-pro-high'; name = 'Gemini 3.8 Pro (High)'; n = ($gv * 2); in = $inG; out = $ouG; think = $thG; cache = $caG; cw = 0; gen = ($gv * 95); ttft = ($gv * 11); cr = ($gv * 2) }
                    $demoAccRows += [pscustomobject]@{ d = $ds; p = 'gemini'; a = '__main__'; n = $gv; in = [int64]($inG * 0.65); out = [int64]($ouG * 0.65); cache = [int64]($caG * 0.65); cw = 0; gen = ($gv * 60) }
                    $demoAccRows += [pscustomobject]@{ d = $ds; p = 'gemini'; a = 'work';     n = $gv; in = [int64]($inG * 0.35); out = [int64]($ouG * 0.35); cache = [int64]($caG * 0.35); cw = 0; gen = ($gv * 35) }
                    if ($i % 2 -eq 0) {
                        $demoRows += [pscustomobject]@{ d = $ds; p = 'gemini'; m = 'claude-sonnet-4-6'; name = 'Claude Sonnet 4.6 (Thinking)'; n = [int]([math]::Max(4, $gv / 2)); in = [int64]($gv * 110000); out = [int64]($gv * 24000); think = [int64]($gv * 12000); cache = [int64]($gv * 620000); cw = 0; gen = ($gv * 28); ttft = ($gv * 4); cr = [int]([math]::Max(4, $gv / 2)) }
                    }
                    $demoConvs += , @($ds); $demoConvsG += , @($ds)
                }
                if ($cv -gt 0) {
                    $inC = [int64]($cv * 310000); $caC = [int64]($cv * 2100000); $ouC = [int64]($cv * 46000); $thC = [int64]($cv * 18000)
                    $demoRows += [pscustomobject]@{ d = $ds; p = 'codex'; m = 'gpt-5.3-codex'; name = 'GPT-5.3 Codex'; n = [int]($cv * 1.5); in = $inC; out = $ouC; think = $thC; cache = $caC; cw = 0; gen = ($cv * 70); ttft = 0; cr = 0 }
                    $demoAccRows += [pscustomobject]@{ d = $ds; p = 'codex'; a = 'codex:__main__'; n = $cv; in = [int64]($inC * 0.6); out = [int64]($ouC * 0.6); cache = [int64]($caC * 0.6); cw = 0; gen = ($cv * 42) }
                    $demoAccRows += [pscustomobject]@{ d = $ds; p = 'codex'; a = 'codex:work';     n = [int]($cv * 0.5); in = [int64]($inC * 0.4); out = [int64]($ouC * 0.4); cache = [int64]($caC * 0.4); cw = 0; gen = ($cv * 28) }
                    $demoConvs += , @($ds); $demoConvsC += , @($ds)
                }
                $demoAct += [pscustomobject]@{ d = $ds; min = ($gv * 1.4 + $cv * 1.1); g_min = ($gv * 1.4); c_min = ($cv * 1.1); steps = ($gv + $cv); g_steps = $gv; c_steps = $cv }
            }
            $script:StatsData['__all__'] = [pscustomobject]@{
                conversations = $demoConvs.Count
                rows          = $demoRows
                acc_rows      = $demoAccRows
                activity      = $demoAct
                convs         = $demoConvs
                convs_g       = $demoConvsG
                convs_c       = $demoConvsC
                At            = (Get-Date)
            }
            $SvcGemini.IsChecked = $true; $SvcCodex.IsChecked = $true
            Show-Stats '__all__'
            $Window.Height = 995
        }
        'codex' { Set-Provider 'codex' -NoSave }
        'codex-create' { Set-Provider 'codex' -NoSave; Show-CodexCreate }
        'create' { Show-Create; $ModeClone.IsChecked = $true; $NewName.Text = 'work'; $NewError.Text = 'Пример ошибки'; $NewError.Visibility = 'Visible' }
        'delete' { $script:MenuTarget = 'second'; Invoke-MenuAction 'delete' }
        'settings' { Show-AccountSettings '__main__' }
        'app-settings' { Show-AppSettings }
        'settings-codex' { Set-Provider 'codex' -NoSave; Show-AccountSettings 'codex:__main__' }
        'toast'  { Show-Toast 'Профиль «work» создан. Войдите в Google в открывшемся окне.' }
        'closeall' { $script:MainPids = @(1); Render; $BtnStopAll.RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Primitives.ButtonBase]::ClickEvent))) }
        { $_ -like 'stats*' } {
            # stats, stats-all, stats-codex, stats-7, stats-7-__all__, stats-all-second, ...
            $parts = $_ -split '-'
            $key = if ($_ -eq 'stats-all') { '__all__' } elseif ($_ -eq 'stats-codex') { 'codex:__main__' } elseif ($parts.Count -gt 2) { $parts[2] } else { '__main__' }
            $period = if ($_ -notin 'stats-all', 'stats-codex' -and $parts.Count -gt 1 -and $parts[1]) { $parts[1] } else { '' }
            $targets = @(Get-StatsTargets $key)
            $flagArgs = @(if ($key -eq '__all__') { '--mixed' } elseif ($key -like 'codex:*') { '--codex' })
            $raw = if ($targets.Count) { (& $script:Python -I $script:StatsPy @flagArgs @targets) -join '' } else { '{"conversations":0,"rows":[],"acc_rows":[],"activity":[],"convs":[]}' }
            $d = $raw | ConvertFrom-Json; $d | Add-Member -NotePropertyName At -NotePropertyValue (Get-Date)
            $script:StatsData[$key] = $d
            if ($period) { $script:StatsPeriod = $period; ($PeriodToday, $Period7, $Period30, $PeriodAll | Where-Object { $_.Tag -eq $period }).IsChecked = $true }
            Show-Stats $key
            $Window.Height = 1100   # в снимке видно всё содержимое без прокрутки
        }
    }
    $Window.Add_ContentRendered({
        $Window.Dispatcher.BeginInvoke([Action]{
            $w = [int]$Window.ActualWidth; $h = [int]$Window.ActualHeight
            $bmp = New-Object Windows.Media.Imaging.RenderTargetBitmap($w, $h, 96, 96, [Windows.Media.PixelFormats]::Pbgra32)
            $bmp.Render($Window.Content)
            $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder
            $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bmp))
            $fs = [IO.File]::Create($Snapshot); $enc.Save($fs); $fs.Close()
            $Window.Close()
        }, [Windows.Threading.DispatcherPriority]::ApplicationIdle) | Out-Null
    })
} else {
    Start-QuotaQuery
    Start-CodexQuotaQuery
    $dueUpdate = ($script:UpdateCheckAt -le [datetime]::MinValue) -or (((Get-Date).ToUniversalTime() - $script:UpdateCheckAt.ToUniversalTime()).TotalHours -ge 4)
    if ($script:AutoCheckUpdates -and $dueUpdate) {
        Start-UpdateCheck
    }
    $Timer.Start()
}

[void]$Window.ShowDialog()
