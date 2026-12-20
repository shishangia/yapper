using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using Button = System.Windows.Controls.Button;
using ProgressBar = System.Windows.Controls.ProgressBar;

namespace Yapper.Windows;

/// Asks before the spoken language moves to Hinglish. It names the model, its download size while it is
/// missing, and the tradeoff. Switch downloads the model with progress and closes once it is ready; Cancel
/// keeps the previous language.
public sealed class LanguageSwitchDialog : Window
{
    private readonly CancellationTokenSource cancellation = new();
    private bool downloading;

    public LanguageSwitchDialog(SpeechModel model, ModelStore models)
    {
        SetResourceReference(StyleProperty, typeof(Window));
        Title = "Yapper · Spoken language"; Width = 460; SizeToContent = SizeToContent.Height;
        ResizeMode = ResizeMode.NoResize; ShowInTaskbar = false;
        WindowStartupLocation = WindowStartupLocation.CenterOwner;
        SourceInitialized += (_, _) => AppTheme.ApplyTitleBar(this);
        var ready = models.Ready(model);
        var size = model.Assets.Sum(a => a.Size) / 1_000_000;
        var root = new StackPanel { Margin = new Thickness(24) };
        root.Children.Add(new TextBlock { Text = "Switch to Hinglish?", Style = (Style)FindResource("SectionTitle") });
        root.Children.Add(new TextBlock
        {
            Text = ready ? $"Yapper will use {model.Name}, which is on this PC." : $"Yapper will use {model.Name}, a {size:N0} MB download.",
            TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 8, 0, 0),
        });
        root.Children.Add(new TextBlock
        {
            Text = "It writes Hindi and English in Latin script, the way you would type them. For English alone, English is much faster.",
            Style = (Style)FindResource("Caption"), TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 6, 0, 0),
        });
        var progress = new ProgressBar { Height = 6, Maximum = 1, Margin = new Thickness(0, 16, 0, 0), Visibility = Visibility.Collapsed };
        AutomationProperties.SetName(progress, "Downloading " + model.Name);
        var status = new TextBlock { Style = (Style)FindResource("Caption"), TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 6, 0, 0) };
        AutomationProperties.SetAutomationId(status, "languageSwitchStatus");
        root.Children.Add(progress);
        root.Children.Add(status);
        var actions = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(0, 20, 0, 0) };
        var cancel = new Button { Content = "Cancel", IsCancel = true, MinWidth = 90 };
        var switchButton = new Button { Content = "Switch", IsDefault = true, MinWidth = 90, Margin = new Thickness(8, 0, 0, 0), Style = (Style)FindResource("PrimaryAction") };
        AutomationProperties.SetAutomationId(cancel, "languageSwitchCancel");
        AutomationProperties.SetAutomationId(switchButton, "languageSwitchConfirm");
        actions.Children.Add(cancel);
        actions.Children.Add(switchButton);
        root.Children.Add(actions);
        Content = root;
        Closing += (_, _) => { if (downloading) cancellation.Cancel(); };
        switchButton.Click += async (_, _) =>
        {
            if (models.Ready(model)) { DialogResult = true; return; }
            downloading = true;
            switchButton.IsEnabled = false;
            progress.Visibility = Visibility.Visible;
            status.Text = "Downloading… Yapper keeps your current language until it finishes.";
            var reporter = new Progress<(string Stage, double Value)>(p =>
            {
                progress.Value = p.Value;
                status.Text = $"Downloading… {p.Value:P0}. Yapper keeps your current language until it finishes.";
            });
            try
            {
                await Task.Run(() => models.Download(model, false, reporter, cancellation.Token));
                downloading = false;
                DialogResult = true;
            }
            catch (OperationCanceledException) { }
            catch (Exception error)
            {
                downloading = false;
                switchButton.IsEnabled = true;
                progress.Visibility = Visibility.Collapsed;
                status.Text = "Download failed. " + error.Message;
            }
        };
    }
}
