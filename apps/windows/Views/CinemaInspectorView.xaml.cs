using System.Globalization;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Scena.Windows.Services;
using Scena.Windows.ViewModels;

namespace Scena.Windows.Views;

public sealed partial class CinemaInspectorView : UserControl
{
    private CinemaStageViewModel? _vm;
    private bool _suppressUi;
    private readonly Slider[] _bandSliders = new Slider[10];
    private readonly TextBlock[] _bandValueLabels = new TextBlock[10];

    public event EventHandler? CloseRequested;

    public CinemaInspectorView()
    {
        InitializeComponent();
        BuildEqBands();
        ApplyLocalization();
    }

    private void ApplyLocalization()
    {
        InspectorHeaderText.Text = LocalizedStrings.Get("nav_inspector", "Inspector");
        string closeLabel = LocalizedStrings.Get("inspector_close", "Close Inspector");
        ToolTipService.SetToolTip(InspectorCloseButton, closeLabel);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(InspectorCloseButton, closeLabel);

        MediaInfoHeader.Text = LocalizedStrings.Get("inspector_mediaInfo", "Media Info");
        AudioHeader.Text = LocalizedStrings.Get("inspector_winCinemainspectorviewAudio10BandEq", "Audio & 10-Band EQ");
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(EqEnableToggle, LocalizedStrings.Get("inspector_a11y_eqEnable", "Enable 10-band EQ"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(EqPresetCombo, LocalizedStrings.Get("inspector_a11y_eqPreset", "EQ Preset"));

        AudioBoostLabel.Text = LocalizedStrings.Get("inspector_winCinemainspectorviewAudioBoost0200", "Audio Boost (0–200%)");
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(AudioBoostSlider, LocalizedStrings.Get("inspector_a11y_audioBoostSlider", "Audio volume boost 0 to 200 percent"));
        AudioDelayLabel.Text = LocalizedStrings.Get("audio_delay", "Audio Delay");
        DelayMinus50Button.Content = LocalizedStrings.Get("inspector_audioDelayMinusShort", "-50");
        DelayPlus50Button.Content = LocalizedStrings.Get("inspector_audioDelayPlusShort", "+50");
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(DelayMinus50Button, LocalizedStrings.Get("inspector_a11y_audioDelayMinus", "Audio delay minus 50 ms"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(DelayPlus50Button, LocalizedStrings.Get("inspector_a11y_audioDelayPlus", "Audio delay plus 50 ms"));

        OutputDeviceCombo.Header = LocalizedStrings.Get("audio_outputDevice", "Output Device");
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(OutputDeviceCombo, LocalizedStrings.Get("inspector_a11y_outputDevice", "Audio output device"));

        VideoHeader.Text = LocalizedStrings.Get("inspector_winCinemainspectorviewVideoTransform", "Video Transform");
        AspectCombo.Header = LocalizedStrings.Get("inspector_aspectRatio", "Aspect Ratio");
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(AspectCombo, LocalizedStrings.Get("inspector_a11y_videoAspectRatio", "Video aspect ratio"));
        if (AspectCombo.Items.Count > 0 && AspectCombo.Items[0] is ComboBoxItem autoItem)
        {
            autoItem.Content = LocalizedStrings.Get("aspect_auto", "Auto");
        }
        if (AspectCombo.Items.Count > 3 && AspectCombo.Items[3] is ComboBoxItem cinemaItem)
        {
            cinemaItem.Content = LocalizedStrings.Get("inspector_aspectRatioCinema219", "21:9 (2.39:1)");
        }
        LocalizeEqPresetItems();
        ZoomLabel.Text = LocalizedStrings.Get("transform_zoom", "Zoom");
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(ZoomSlider, LocalizedStrings.Get("inspector_a11y_videoZoom", "Video zoom"));

        RotateButton.Content = LocalizedStrings.Get("inspector_rotate90Short", "90°");
        string rotA11y = LocalizedStrings.Get("inspector_a11y_rotate90", "Rotate video 90 degrees");
        ToolTipService.SetToolTip(RotateButton, rotA11y);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(RotateButton, rotA11y);

        FlipHToggle.Content = LocalizedStrings.Get("inspector_flipHShort", "H");
        string flipHA11y = LocalizedStrings.Get("inspector_a11y_flipHorizontal", "Flip video horizontally");
        ToolTipService.SetToolTip(FlipHToggle, flipHA11y);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(FlipHToggle, flipHA11y);

        FlipVToggle.Content = LocalizedStrings.Get("inspector_flipVShort", "V");
        string flipVA11y = LocalizedStrings.Get("inspector_a11y_flipVertical", "Flip video vertically");
        ToolTipService.SetToolTip(FlipVToggle, flipVA11y);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(FlipVToggle, flipVA11y);

        string shotLabel = LocalizedStrings.Get("inspector_takeScreenshot", "Take Screenshot");
        ToolTipService.SetToolTip(InspectorScreenshotButton, shotLabel);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(InspectorScreenshotButton, LocalizedStrings.Get("inspector_a11y_takeScreenshot", "Take screenshot"));

        AbHeader.Text = LocalizedStrings.Get("abLoop_sectionTitle", "A–B Loop");
        SetAButton.Content = LocalizedStrings.Get("abLoop_setA", "Set A");
        SetBButton.Content = LocalizedStrings.Get("abLoop_setB", "Set B");
        ClearAbButton.Content = LocalizedStrings.Get("abLoop_clear", "Clear");
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(SetAButton, LocalizedStrings.Get("inspector_a11y_setPointA", "Set A loop point"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(SetBButton, LocalizedStrings.Get("inspector_a11y_setPointB", "Set B loop point"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(ClearAbButton, LocalizedStrings.Get("inspector_a11y_clearLoop", "Clear A–B loop"));

        ChaptersHeader.Text = LocalizedStrings.Get("chapters_sectionTitle", "Chapters");
        QueueHeader.Text = LocalizedStrings.Get("queue_sectionTitle", "Up Next");
    }

    private void BuildEqBands()
    {
        EqBandsGrid.ColumnDefinitions.Clear();
        EqBandsGrid.Children.Clear();

        for (int i = 0; i < 10; i++)
        {
            int bandIdx = i;
            EqBandsGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

            var colStack = new Grid { RowSpacing = 2 };
            colStack.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            colStack.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            colStack.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

            var valLabel = new TextBlock
            {
                Text = "0",
                FontSize = 9,
                HorizontalAlignment = HorizontalAlignment.Center,
                Foreground = (Brush)Application.Current.Resources["ScenaBrushCinemaSubText"],
            };
            var slider = new Slider
            {
                Orientation = Orientation.Vertical,
                Minimum = -12,
                Maximum = 12,
                StepFrequency = 0.5,
                Value = 0,
                Height = 84,
                HorizontalAlignment = HorizontalAlignment.Center,
            };
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(slider, $"InspectorEqBand{i}");
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(slider, $"EQ {AudioDspPresets.FrequencyLabels[i]} Hz");
            slider.ValueChanged += (_, args) =>
            {
                valLabel.Text = args.NewValue.ToString("+0;-0;0", CultureInfo.InvariantCulture);
                if (!_suppressUi && _vm is not null)
                {
                    _vm.SetEqBandGain(bandIdx, args.NewValue);
                }
            };

            var freqLabel = new TextBlock
            {
                Text = AudioDspPresets.FrequencyLabels[i],
                FontSize = 9,
                HorizontalAlignment = HorizontalAlignment.Center,
                Foreground = (Brush)Application.Current.Resources["ScenaBrushCinemaSubText"],
            };

            Grid.SetRow(valLabel, 0);
            Grid.SetRow(slider, 1);
            Grid.SetRow(freqLabel, 2);
            colStack.Children.Add(valLabel);
            colStack.Children.Add(slider);
            colStack.Children.Add(freqLabel);

            Grid.SetColumn(colStack, i);
            EqBandsGrid.Children.Add(colStack);
            _bandSliders[i] = slider;
            _bandValueLabels[i] = valLabel;
        }
    }

    public void Bind(CinemaStageViewModel vm)
    {
        _vm = vm;
        RefreshAll();
    }

    public void RefreshAll()
    {
        if (_vm is null) return;
        _suppressUi = true;
        try
        {
            MediaTitleText.Text = _vm.Title;
            MediaBadgeText.Text = _vm.MediaBadge;
            MediaPathText.Text = _vm.CurrentMediaPath;

            EqEnableToggle.IsOn = App.Services.Preferences.Current.AudioEQEnabled;
            string preset = App.Services.Preferences.Current.AudioEQPreset;
            for (int i = 0; i < EqPresetCombo.Items.Count; i++)
            {
                if (EqPresetCombo.Items[i] is ComboBoxItem item && string.Equals(item.Tag as string, preset, StringComparison.OrdinalIgnoreCase))
                {
                    EqPresetCombo.SelectedIndex = i;
                    break;
                }
            }
            var gains = _vm.GetActiveEqBands();
            for (int i = 0; i < 10; i++)
            {
                double g = i < gains.Length ? gains[i] : 0;
                _bandSliders[i].Value = g;
                _bandValueLabels[i].Text = g.ToString("+0;-0;0", CultureInfo.InvariantCulture);
            }

            AudioBoostSlider.Value = _vm.VolumePercent;
            UpdateBoostColor(_vm.VolumePercent);
            AudioDelayValueText.Text = $"{_vm.AudioDelayMs:+0;-0;0}ms";
            string targetAspect = _vm.VideoAspect;
            int aspectIndex = 0;
            for (int i = 0; i < AspectCombo.Items.Count; i++)
            {
                if (AspectCombo.Items[i] is ComboBoxItem item && string.Equals(item.Tag as string, targetAspect, StringComparison.OrdinalIgnoreCase))
                {
                    aspectIndex = i;
                    break;
                }
            }
            AspectCombo.SelectedIndex = aspectIndex;
            ZoomSlider.Value = _vm.VideoZoom;
            ZoomValueText.Text = _vm.VideoZoom.ToString("0.00", CultureInfo.InvariantCulture);
            FlipHToggle.IsChecked = _vm.VideoFlipH;
            FlipVToggle.IsChecked = _vm.VideoFlipV;
            AbStatusText.Text = _vm.HasAbLoop ? _vm.AbLoopBadge : (LocalizedStrings.Get("subtitle_off", "Off"));

            PopulateAudioDevices();
            RebuildChapters();
            RebuildQueue();
        }
        finally
        {
            _suppressUi = false;
        }
    }

    private void UpdateBoostColor(double volPercent)
    {
        AudioBoostValueText.Text = $"{Math.Round(volPercent)}%";
        AudioBoostValueText.Foreground = volPercent > 100.5
            ? (Brush)Application.Current.Resources["ScenaBrushAnticipationAmber"]
            : (Brush)Application.Current.Resources["ScenaBrushCinemaText"];
    }

    private void LocalizeEqPresetItems()
    {
        foreach (var obj in EqPresetCombo.Items)
        {
            if (obj is not ComboBoxItem item || item.Tag is not string tag) continue;
            item.Content = tag switch
            {
                "flat" => LocalizedStrings.Get("audio_eqPreset_flat", "Flat"),
                "dialogue" => LocalizedStrings.Get("inspector_winCinemainspectorviewDialogueVoice", "Dialogue / Voice"),
                "bassBoost" => LocalizedStrings.Get("audio_eqPreset_bassBoost", "Bass Boost"),
                "cinema" => LocalizedStrings.Get("audio_eqPreset_cinema", "Cinema"),
                "music" => LocalizedStrings.Get("audio_eqPreset_music", "Music"),
                "lateNight" => LocalizedStrings.Get("audio_eqPreset_lateNight", "Late Night"),
                "trebleLift" => LocalizedStrings.Get("inspector_winCinemainspectorviewTrebleLift", "Treble Lift"),
                "custom" => LocalizedStrings.Get("channels_categoryCustom", "Custom"),
                _ => item.Content,
            };
        }
    }

    private void PopulateAudioDevices()
    {
        OutputDeviceCombo.Items.Clear();
        var devices = App.Services.CinemaPlayer.GetAudioDevices();
        if (devices.Count == 0)
        {
            OutputDeviceCombo.Items.Add(new ComboBoxItem { Content = LocalizedStrings.Get("audio_outputSystemDefault", "System Default"), Tag = "auto" });
            OutputDeviceCombo.SelectedIndex = 0;
            return;
        }
        foreach (var (name, desc) in devices)
        {
            string label = (string.Equals(name, "auto", StringComparison.OrdinalIgnoreCase)
                            || string.Equals(desc, "Autoselect device", StringComparison.OrdinalIgnoreCase))
                ? LocalizedStrings.Get("audio_autoselectDevice", "Autoselect device")
                : desc;
            OutputDeviceCombo.Items.Add(new ComboBoxItem { Content = label, Tag = name });
        }
        OutputDeviceCombo.SelectedIndex = 0;
    }

    private void RebuildChapters()
    {
        ChaptersStack.Children.Clear();
        if (_vm is null || _vm.Chapters.Count == 0)
        {
            ChaptersSection.Visibility = Visibility.Collapsed;
            return;
        }
        ChaptersSection.Visibility = Visibility.Visible;
        foreach (var ch in _vm.Chapters)
        {
            var btn = new Button
            {
                HorizontalAlignment = HorizontalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Left,
                Padding = SpinaResources.Thickness("ScenaThicknessPadChapterBtn"),
                Content = $"{SubtitleOverlayHelper.FormatTimestamp(ch.TimeSeconds)}  ·  {ch.Title}",
            };
            double target = ch.TimeSeconds;
            btn.Click += (_, _) => App.Services.CinemaPlayer.Seek(target);
            ChaptersStack.Children.Add(btn);
        }
    }

    private void RebuildQueue()
    {
        QueueStack.Children.Clear();
        if (_vm is null || _vm.QueueItems.Count <= 1)
        {
            QueueSection.Visibility = Visibility.Collapsed;
            return;
        }
        QueueSection.Visibility = Visibility.Visible;
        for (int i = 0; i < _vm.QueueItems.Count; i++)
        {
            int idx = i;
            var item = _vm.QueueItems[i];
            var row = new Grid { ColumnSpacing = 4 };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            var labelBtn = new Button
            {
                HorizontalAlignment = HorizontalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Left,
                Background = item.IsCurrent
                    ? SpinaResources.Brush("ScenaBrushQueueActiveFill")
                    : new SolidColorBrush(Microsoft.UI.Colors.Transparent),
                BorderThickness = SpinaResources.Thickness("ScenaThicknessNone"),
                Padding = SpinaResources.Thickness("ScenaThicknessPadCompactIcon"),
                Content = new TextBlock
                {
                    Text = item.Title,
                    Style = SpinaResources.Style("CaptionTextBlockStyle"),
                    TextTrimming = TextTrimming.CharacterEllipsis,
                },
            };
            labelBtn.Click += (_, _) => { _vm.PlayQueueIndex(idx); RebuildQueue(); };

            var upBtn = new Button { Content = "↑", Padding = SpinaResources.Thickness("ScenaThicknessPadQueueBtn"), IsEnabled = idx > 0 };
            upBtn.Click += (_, _) => { _vm.MoveQueueItem(idx, -1); RebuildQueue(); };
            var dnBtn = new Button { Content = "↓", Padding = SpinaResources.Thickness("ScenaThicknessPadQueueBtn"), IsEnabled = idx + 1 < _vm.QueueItems.Count };
            dnBtn.Click += (_, _) => { _vm.MoveQueueItem(idx, 1); RebuildQueue(); };

            Grid.SetColumn(labelBtn, 0);
            Grid.SetColumn(upBtn, 1);
            Grid.SetColumn(dnBtn, 2);
            row.Children.Add(labelBtn);
            row.Children.Add(upBtn);
            row.Children.Add(dnBtn);
            QueueStack.Children.Add(row);
        }
    }

    private void CloseButton_Click(object sender, RoutedEventArgs e) => CloseRequested?.Invoke(this, EventArgs.Empty);

    private void EqEnableToggle_Toggled(object sender, RoutedEventArgs e)
    {
        if (!_suppressUi && _vm is not null) _vm.SetEqEnabled(EqEnableToggle.IsOn);
    }

    private void EqPresetCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_suppressUi && _vm is not null && EqPresetCombo.SelectedItem is ComboBoxItem item && item.Tag is string tag)
        {
            if (tag != "custom")
            {
                _vm.ApplyEqPreset(tag);
                RefreshAll();
            }
        }
    }

    private void AudioBoostSlider_ValueChanged(object sender, Microsoft.UI.Xaml.Controls.Primitives.RangeBaseValueChangedEventArgs e)
    {
        UpdateBoostColor(e.NewValue);
        if (!_suppressUi && _vm is not null) _vm.VolumePercent = e.NewValue;
    }

    private void AudioDelayStep_Click(object sender, RoutedEventArgs e)
    {
        if (_vm is null || sender is not Button btn || !int.TryParse(btn.Tag as string, out int delta)) return;
        _vm.AdjustAudioDelayMs(delta);
        AudioDelayValueText.Text = $"{_vm.AudioDelayMs:+0;-0;0}ms";
    }

    private void OutputDeviceCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_suppressUi && OutputDeviceCombo.SelectedItem is ComboBoxItem item && item.Tag is string name)
        {
            App.Services.CinemaPlayer.SetAudioDevice(name);
        }
    }

    private void AspectCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_suppressUi && _vm is not null && AspectCombo.SelectedItem is ComboBoxItem item && item.Tag is string aspect)
        {
            _vm.SetVideoAspect(aspect);
            WindowHelper.MainWindow?.OnCinemaVideoAspectChanged();
        }
    }

    private void ZoomSlider_ValueChanged(object sender, Microsoft.UI.Xaml.Controls.Primitives.RangeBaseValueChangedEventArgs e)
    {
        ZoomValueText.Text = e.NewValue.ToString("0.00", CultureInfo.InvariantCulture);
        if (!_suppressUi && _vm is not null) _vm.SetVideoZoom(e.NewValue);
    }

    private void RotateButton_Click(object sender, RoutedEventArgs e) => _vm?.RotateVideo90();
    private void FlipToggle_Click(object sender, RoutedEventArgs e) =>
        _vm?.SetVideoFlip(FlipHToggle.IsChecked == true, FlipVToggle.IsChecked == true);
    private void ScreenshotButton_Click(object sender, RoutedEventArgs e) => _vm?.CaptureScreenshot();
    private void SetAButton_Click(object sender, RoutedEventArgs e) { _vm?.SetAbLoopA(); RefreshAll(); }
    private void SetBButton_Click(object sender, RoutedEventArgs e) { _vm?.SetAbLoopB(); RefreshAll(); }
    private void ClearAbButton_Click(object sender, RoutedEventArgs e) { _vm?.ClearAbLoop(); RefreshAll(); }
}
