// ============================================================================
// File : MainWindow.xaml.cs
//
// IMPROVEMENTS IMPLEMENTED IN THIS VERSION
// ─────────────────────────────────────────
//
// IMPROVEMENT 1 & 2 -- Unified sentence display with live cursor highlight
// ──────────────────────────────────────────────────────────────────────────
// Old design: two separate boxes -- a plain sentence TextBlock above and a
// RichTextBox for typed text below.  The user had to visually map between
// them, which broke down immediately on space characters (invisible) and
// after the first mistake (alignment shifted).
//
// New design: ONE RichTextBox (SentenceRTB) shows the entire sentence.
// RenderSentence() is called on every keypress and rebuilds the paragraph
// from scratch.  Each character gets one of four visual states:
//
//   CORRECT   : green foreground, transparent background
//   WRONG     : red foreground, dark-red background (#500000)
//               Space errors show a middle-dot (·) so the mistake is visible
//   CURSOR    : cyan foreground, teal background (#003C50)
//               Bold + Underline so it stands out on any character
//               Space cursor shows open-box (␣) so position is always clear
//   UNTYPED   : dim grey (#666666), transparent background
//
// The cursor (cyan block) always sits at exactly the next character to type.
// After the final character an end-of-line cursor indicator is appended.
//
// This is identical to how professional typing sites (monkeytype, typeracer,
// keybr) work and makes position tracking effortless.
//
// IMPROVEMENT 3 -- Countdown mode: early finish and correct time tracking
// ──────────────────────────────────────────────────────────────────────────
// Old bug: pressing Enter in Countdown mode did nothing.  The timer always
// ran the full 30 seconds.  Results always used elapsedSec = 30.
//
// Fixes applied:
//   A. Window_KeyDown handles Key.Enter for mode 2 the same as mode 1.
//      FinishTest() is called immediately and _stopwatch.Stop() captures
//      the ACTUAL elapsed time (e.g. 12 seconds, not 30).
//   B. _finishCalled flag prevents FinishTest() from running twice when
//      both Enter and the next CdTimer_Tick fire within the same 100ms window.
//   C. CdTimer_Tick still handles the natural 30-second timeout path.
//   D. CountdownBar ProgressBar shrinks visually in real time and turns red
//      when <= 5 seconds remain.
//   E. CountdownSecLabel / CountdownLabel / CountdownSecSuffix in the status
//      bar always show the live remaining time in large bold text.
//
// ADDITIONAL: Live statistics cards
// ──────────────────────────────────
// Four styled cards (WPM, ACCURACY, CHARS, ERRORS) update on every keypress.
// ERRORS is computed in pure C# (no DLL call) so it adds zero latency.
// WPM and ACCURACY call the DLL only while the timer is running.
// ============================================================================

using System;
using System.Diagnostics;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;

namespace TypingSpeedTesterGUI
{
    public partial class MainWindow : Window
    {
        // ── Colour palette ────────────────────────────────────────────────────
        private static readonly SolidColorBrush ColGreen    = new(Color.FromRgb(  0, 220,   0));
        private static readonly SolidColorBrush ColRed      = new(Color.FromRgb(255,  68,  68));
        private static readonly SolidColorBrush ColGrey     = new(Color.FromRgb(102, 102, 102));
        private static readonly SolidColorBrush ColCyan     = new(Color.FromRgb(  0, 255, 255));
        private static readonly SolidColorBrush ColYellow   = new(Color.FromRgb(255, 255,   0));
        private static readonly SolidColorBrush ColWhite    = new(Color.FromRgb(240, 240, 240));

        // Cursor character background: teal, visible on any character
        private static readonly SolidColorBrush ColCursorBg = new(Color.FromRgb(  0,  60,  80));
        // Wrong character background: dark red, makes space errors visible
        private static readonly SolidColorBrush ColErrBg    = new(Color.FromRgb( 80,   0,   0));
        // Countdown bar danger colour
        private static readonly SolidColorBrush ColOrange   = new(Color.FromRgb(255, 140,   0));

        private static readonly SolidColorBrush ColTransp   = Brushes.Transparent;

        // ── Test state ────────────────────────────────────────────────────────
        private int    _difficulty;          // 1=Easy  2=Medium  3=Hard
        private int    _mode;               // 1=Normal  2=Countdown  3=Live
        private string _sentence  = "";     // sentence from the DLL
        private string _typed     = "";     // what the user has typed so far
        private bool   _timerStarted;       // true after first keypress
        private bool   _finishCalled;       // guard: prevents double FinishTest()

        private readonly Stopwatch       _stopwatch = new();
        private readonly DispatcherTimer _cdTimer   = new();
        private const    int             CdSeconds  = 30;

        // Session-best scores (persisted across retries until app closes)
        private int _bestWPM;
        private int _bestAccuracy;

        // ── Constructor ───────────────────────────────────────────────────────
        public MainWindow()
        {
            InitializeComponent();

            // Seed the assembly PRNG once at startup
            TypingEngine.Randomize();

            // Countdown timer ticks every 100ms while test is running
            _cdTimer.Interval = TimeSpan.FromMilliseconds(100);
            _cdTimer.Tick    += CdTimer_Tick;

            // All keyboard input captured at Window level so focus never
            // moves to any control inside the test screen
            KeyDown   += Window_KeyDown;
            TextInput += Window_TextInput;

            ShowMenu();
        }

        // ════════════════════════════════════════════════════════════════════
        // SCREEN NAVIGATION HELPERS
        // ════════════════════════════════════════════════════════════════════

        private void HideAll()
        {
            MenuScreen        .Visibility = Visibility.Collapsed;
            InstructionsScreen.Visibility = Visibility.Collapsed;
            DifficultyScreen  .Visibility = Visibility.Collapsed;
            ModeScreen        .Visibility = Visibility.Collapsed;
            TestScreen        .Visibility = Visibility.Collapsed;
            ResultScreen      .Visibility = Visibility.Collapsed;
        }

        private void ShowMenu()
        {
            HideAll();
            if (_bestWPM > 0)
            {
                BestScoreText.Text =
                    $"BEST THIS SESSION  =>  WPM: {_bestWPM}   Accuracy: {_bestAccuracy}%";
                BestScoreText.Visibility = Visibility.Visible;
            }
            MenuScreen.Visibility = Visibility.Visible;
        }

        // ════════════════════════════════════════════════════════════════════
        // BUTTON CLICK HANDLERS
        // ════════════════════════════════════════════════════════════════════

        private void BtnStartTest_Click(object s, RoutedEventArgs e)
        { HideAll(); DifficultyScreen.Visibility = Visibility.Visible; }

        private void BtnInstructions_Click(object s, RoutedEventArgs e)
        { HideAll(); InstructionsScreen.Visibility = Visibility.Visible; }

        private void BtnInstructionsBack_Click(object s, RoutedEventArgs e)
            => ShowMenu();

        private void BtnExit_Click(object s, RoutedEventArgs e)
            => Application.Current.Shutdown();

        private void BtnDifficulty_Click(object s, RoutedEventArgs e)
        {
            _difficulty = int.Parse((string)((Button)s).Tag);
            HideAll();
            ModeScreen.Visibility = Visibility.Visible;
        }

        private void BtnDiffBack_Click(object s, RoutedEventArgs e)
            => ShowMenu();

        private void BtnMode_Click(object s, RoutedEventArgs e)
        {
            _mode = int.Parse((string)((Button)s).Tag);
            StartTest();
        }

        private void BtnModeBack_Click(object s, RoutedEventArgs e)
        { HideAll(); DifficultyScreen.Visibility = Visibility.Visible; }

        private void BtnRetry_Click(object s, RoutedEventArgs e)
            => StartTest();

        private void BtnMainMenu_Click(object s, RoutedEventArgs e)
            => ShowMenu();

        // ════════════════════════════════════════════════════════════════════
        // START TEST -- resets all state and shows the test screen
        // ════════════════════════════════════════════════════════════════════

        private void StartTest()
        {
            // Load a fresh random sentence from the assembly DLL
            _sentence     = TypingEngine.GetSentence(_difficulty);
            _typed        = "";
            _timerStarted = false;
            _finishCalled = false;
            _stopwatch.Reset();
            _cdTimer.Stop();

            // ── Info bar ──────────────────────────────────────────────────────
            TestModeLabel.Text = _mode switch
            {
                1 => $"Normal Mode  |  {DifficultyName(_difficulty)}",
                2 => $"Countdown Mode  |  {DifficultyName(_difficulty)}",
                3 => $"Live Speed Test (Strict)  |  {DifficultyName(_difficulty)}",
                _ => ""
            };
            ElapsedLabel.Text = "";

            // ── Sentence area label ───────────────────────────────────────────
            SentenceModeLabel.Text = _mode switch
            {
                1 => "Type the sentence below  (Backspace to correct, Enter when done)",
                2 => "Type the sentence below  (Enter to finish early, or type until time runs out)",
                3 => "Type the sentence below  (Strict: no backspace, errors shown in red)",
                _ => ""
            };

            // ── Hint label ────────────────────────────────────────────────────
            HintLabel.Text = _mode switch
            {
                1 => "Green = correct  |  Red = wrong  |  Cyan underline = current position  |  Enter to finish",
                2 => "Green = correct  |  Red = wrong  |  Cyan underline = current position  |  Enter to finish early",
                3 => "Backspace disabled  |  Green = correct  |  Red = wrong  |  No corrections allowed",
                _ => ""
            };

            // ── Countdown bar (mode 2 only) ───────────────────────────────────
            CountdownBar.Value      = CdSeconds;
            CountdownBar.Foreground = ColCyan;
            CountdownBar.Visibility = (_mode == 2) ? Visibility.Visible : Visibility.Collapsed;

            // ── Countdown display in status bar ───────────────────────────────
            var cdVis = (_mode == 2) ? Visibility.Visible : Visibility.Collapsed;
            CountdownSecLabel .Visibility = cdVis;
            CountdownLabel    .Visibility = cdVis;
            CountdownSecSuffix.Visibility = cdVis;
            CountdownLabel.Text       = CdSeconds.ToString();
            CountdownLabel.Foreground = ColYellow;

            // ── Timer-start hint ──────────────────────────────────────────────
            TimerStartHint.Visibility = Visibility.Visible;

            // ── Live stats cards ──────────────────────────────────────────────
            LiveWPM     .Text = "--";
            LiveAccuracy.Text = "--";
            LiveChars   .Text = "0";
            LiveErrors  .Text = "0";
            LiveErrors  .Foreground = ColGreen;

            // ── Initial sentence render (all grey, cursor at position 0) ──────
            RenderSentence();

            HideAll();
            TestScreen.Visibility = Visibility.Visible;
            Focus();   // keep window focus so KeyDown / TextInput always fire
        }

        private static string DifficultyName(int d) => d switch
        {
            1 => "Easy", 2 => "Medium", 3 => "Hard", _ => ""
        };

        // ════════════════════════════════════════════════════════════════════
        // RENDER SENTENCE WITH CURSOR HIGHLIGHT
        //
        // Called on every keypress.  Rebuilds the RichTextBox paragraph from
        // scratch so every character gets the correct visual state.
        //
        // Character states (in order of priority):
        //
        //   i < _typed.Length  (already typed)
        //     _typed[i] == _sentence[i]  ->  CORRECT  (green)
        //     _typed[i] != _sentence[i]  ->  WRONG    (red fg + dark-red bg)
        //       space errors show middle-dot · so the error is not invisible
        //
        //   i == _typed.Length  (cursor -- next character to type)
        //     ->  CURSOR  (cyan fg + teal bg + bold + underline)
        //       space cursor shows open-box ␣ so position is always visible
        //
        //   i > _typed.Length  (not yet reached)
        //     ->  UNTYPED  (dim grey)
        //
        // After the last sentence character, if the cursor is past the end,
        // a block-cursor indicator ▐ is appended so the user knows they
        // have typed the entire sentence.
        // ════════════════════════════════════════════════════════════════════

        private void RenderSentence()
        {
            var para = new Paragraph
            {
                Margin     = new Thickness(0),
                LineHeight = 36,   // generous so underline decoration is fully visible
            };

            int cursor = _typed.Length;   // index of next character to type

            for (int i = 0; i < _sentence.Length; i++)
            {
                char sc = _sentence[i];

                Run run;

                if (i < cursor)
                {
                    // ── Already typed ─────────────────────────────────────────
                    bool ok = (i < _typed.Length) && (_typed[i] == sc);

                    if (ok)
                    {
                        // Correct character -- green
                        run = new Run(sc.ToString())
                        {
                            Foreground      = ColGreen,
                            Background      = ColTransp,
                            FontSize        = 23,
                            FontWeight      = FontWeights.Normal,
                            TextDecorations = null
                        };
                    }
                    else
                    {
                        // Wrong character.
                        // For a space mistake, show middle-dot so the error
                        // is visible (a plain red space looks like nothing).
                        string shown = (sc == ' ') ? "\u00B7" : sc.ToString();

                        run = new Run(shown)
                        {
                            Foreground      = ColRed,
                            Background      = ColErrBg,
                            FontSize        = 23,
                            FontWeight      = FontWeights.Bold,
                            TextDecorations = null
                        };
                    }
                }
                else if (i == cursor)
                {
                    // ── Cursor position (next character to type) ──────────────
                    // Space cursor shows open-box ␣ (U+2423) so the position
                    // is always crystal-clear regardless of surrounding chars.
                    string shown = (sc == ' ') ? "\u2423" : sc.ToString();

                    run = new Run(shown)
                    {
                        Foreground      = ColCyan,
                        Background      = ColCursorBg,
                        FontSize        = 23,
                        FontWeight      = FontWeights.Bold,
                        TextDecorations = TextDecorations.Underline
                    };
                }
                else
                {
                    // ── Not yet reached -- dim grey ───────────────────────────
                    run = new Run(sc.ToString())
                    {
                        Foreground      = ColGrey,
                        Background      = ColTransp,
                        FontSize        = 23,
                        FontWeight      = FontWeights.Normal,
                        TextDecorations = null
                    };
                }

                para.Inlines.Add(run);
            }

            // After all characters: if cursor is at or past end of sentence,
            // show a block-cursor end indicator so user knows they are done.
            if (cursor >= _sentence.Length && _sentence.Length > 0)
            {
                para.Inlines.Add(new Run(" \u258C")   // ▌ left-half block as cursor
                {
                    Foreground = ColCyan,
                    FontSize   = 23,
                    FontWeight = FontWeights.Bold
                });
            }

            SentenceRTB.Document.Blocks.Clear();
            SentenceRTB.Document.Blocks.Add(para);
        }

        // ════════════════════════════════════════════════════════════════════
        // LIVE STATISTICS UPDATE
        //
        // ERRORS: counted in pure C# (no DLL call) -- zero added latency.
        // WPM, ACCURACY: call the DLL only while the timer is running and
        //   at least 1 second has elapsed to avoid divide-by-zero.
        // ════════════════════════════════════════════════════════════════════

        private void UpdateLiveStats()
        {
            // ── Char count and error count (always update) ────────────────────
            int chars  = _typed.Length;
            int errors = 0;
            int compareLen = Math.Min(_typed.Length, _sentence.Length);
            for (int i = 0; i < compareLen; i++)
                if (_typed[i] != _sentence[i]) errors++;
            // Extra characters typed past the sentence length count as errors
            if (_typed.Length > _sentence.Length)
                errors += _typed.Length - _sentence.Length;

            LiveChars .Text       = chars.ToString();
            LiveErrors.Text       = errors.ToString();
            LiveErrors.Foreground = (errors == 0) ? ColGreen : ColRed;

            // ── WPM and accuracy (only when timer is running) ─────────────────
            if (!_timerStarted)
            {
                LiveWPM     .Text = "--";
                LiveAccuracy.Text = "--";
                return;
            }

            int elapsed = Math.Max(1, (int)_stopwatch.Elapsed.TotalSeconds);
            int wpm     = TypingEngine.GetWPM(chars, elapsed);
            int acc     = TypingEngine.GetAccuracy(_typed, _sentence, _mode == 2 ? 2 : 1);

            LiveWPM     .Text       = wpm.ToString();
            LiveAccuracy.Text       = $"{acc}%";
            LiveAccuracy.Foreground = acc >= 90 ? ColGreen : (acc >= 70 ? ColYellow : ColRed);

            // ── Countdown display ─────────────────────────────────────────────
            if (_mode == 2)
            {
                int left = Math.Max(0, CdSeconds - elapsed);

                CountdownLabel.Text = left.ToString();

                if (left <= 5)
                {
                    // Danger zone: red label + orange bar
                    CountdownLabel.Foreground = ColRed;
                    CountdownBar  .Foreground = ColOrange;
                }
                else
                {
                    CountdownLabel.Foreground = ColYellow;
                    CountdownBar  .Foreground = ColCyan;
                }

                CountdownBar.Value = left;
            }
            else
            {
                ElapsedLabel.Text = $"Time: {elapsed}s";
            }
        }

        // ════════════════════════════════════════════════════════════════════
        // KEYBOARD INPUT -- Window level so focus never leaves the window
        // ════════════════════════════════════════════════════════════════════

        private void Window_KeyDown(object sender, KeyEventArgs e)
        {
            if (TestScreen.Visibility != Visibility.Visible) return;

            // ── Backspace (Normal Mode only) ──────────────────────────────────
            if (e.Key == Key.Back)
            {
                if (_mode == 1 && _typed.Length > 0)
                {
                    EnsureTimerStarted();
                    _typed = _typed[..^1];
                    RenderSentence();
                    UpdateLiveStats();
                }
                e.Handled = true;
                return;
            }

            // ── Enter: finish Normal Mode; allow early finish in Countdown ────
            if (e.Key == Key.Enter)
            {
                if (_mode == 1 && _timerStarted)
                {
                    FinishTest();
                    e.Handled = true;
                }
                else if (_mode == 2 && _timerStarted)
                {
                    // Early finish: stopwatch stops NOW, not at 30 seconds.
                    // elapsedSec in FinishTest() will reflect actual typing time.
                    FinishTest();
                    e.Handled = true;
                }
                // Mode 3 (Live): Enter ignored -- test ends by typing all chars
            }
        }

        private void Window_TextInput(object sender, TextCompositionEventArgs e)
        {
            if (TestScreen.Visibility != Visibility.Visible) return;
            if (string.IsNullOrEmpty(e.Text)) return;

            char ch = e.Text[0];
            if (ch < ' ') return;   // ignore non-printable control characters

            EnsureTimerStarted();

            switch (_mode)
            {
                case 1: // Normal Mode
                    if (_typed.Length >= 256) return;
                    _typed += ch;
                    RenderSentence();
                    UpdateLiveStats();
                    break;

                case 2: // Countdown Mode
                    if (_typed.Length >= 512) return;
                    _typed += ch;
                    RenderSentence();
                    UpdateLiveStats();
                    break;

                case 3: // Live Speed Test
                    // Accept only up to sentence length (no extras)
                    if (_typed.Length >= _sentence.Length) return;
                    _typed += ch;
                    RenderSentence();
                    UpdateLiveStats();
                    // Auto-finish when the last character of the sentence is typed
                    if (_typed.Length == _sentence.Length)
                        FinishTest();
                    break;
            }
        }

        // ════════════════════════════════════════════════════════════════════
        // TIMER MANAGEMENT
        // ════════════════════════════════════════════════════════════════════

        private void EnsureTimerStarted()
        {
            if (_timerStarted) return;
            _timerStarted = true;
            _stopwatch.Start();
            TimerStartHint.Visibility = Visibility.Collapsed;

            if (_mode == 2)
                _cdTimer.Start();   // only Countdown needs the periodic tick
        }

        // Fires every 100ms during Countdown mode only
        private void CdTimer_Tick(object? sender, EventArgs e)
        {
            if (_finishCalled) return;   // already ended via Enter -- do nothing

            int elapsed = (int)_stopwatch.Elapsed.TotalSeconds;
            int left    = CdSeconds - elapsed;

            if (left <= 0)
            {
                // Natural timeout -- time ran out
                CountdownLabel.Text      = "0";
                CountdownBar  .Value     = 0;
                FinishTest();
                return;
            }

            // Still counting -- update display
            CountdownLabel.Text       = left.ToString();
            CountdownLabel.Foreground = (left <= 5) ? ColRed : ColYellow;
            CountdownBar  .Value      = left;
            CountdownBar  .Foreground = (left <= 5) ? ColOrange : ColCyan;
            UpdateLiveStats();
        }

        // ════════════════════════════════════════════════════════════════════
        // FINISH TEST
        //
        // _finishCalled guard prevents double execution.
        // This can be triggered by:
        //   - Enter key in Normal or Countdown mode
        //   - CdTimer_Tick when 30 seconds expire
        //   - Typing the last character in Live mode
        //
        // In all cases _stopwatch.Stop() is called here, so elapsedSec always
        // reflects the ACTUAL time used -- never a fixed 30 seconds.
        // ════════════════════════════════════════════════════════════════════

        private void FinishTest()
        {
            if (_finishCalled) return;
            _finishCalled = true;

            _cdTimer  .Stop();
            _stopwatch.Stop();

            int elapsedSec = Math.Max(1, (int)_stopwatch.Elapsed.TotalSeconds);
            int modeCode   = (_mode == 2) ? 2 : 1;

            // Call assembly DLL for all stat calculations
            int wpm      = TypingEngine.GetWPM    (_typed.Length, elapsedSec);
            int accuracy = TypingEngine.GetAccuracy(_typed, _sentence, modeCode);
            int mistakes = TypingEngine.GetMistakes(_typed, _sentence, modeCode);
            string rating = TypingEngine.GetRating (wpm);

            // Update session best scores
            if (wpm      > _bestWPM)      _bestWPM      = wpm;
            if (accuracy > _bestAccuracy) _bestAccuracy = accuracy;

            // ── Populate result screen ────────────────────────────────────────
            ResTime    .Text = $"{elapsedSec} second{(elapsedSec == 1 ? "" : "s")}";
            ResChars   .Text = _typed.Length.ToString();
            ResWPM     .Text = wpm.ToString();
            ResAccuracy.Text = $"{accuracy}%";
            ResMistakes.Text = mistakes.ToString();
            ResRating  .Text = rating;

            // Colour-code the values
            ResMistakes.Foreground = (mistakes == 0) ? ColGreen : ColRed;
            ResWPM     .Foreground = ColGreen;
            ResAccuracy.Foreground = accuracy switch
            {
                >= 95 => ColGreen,
                >= 80 => ColYellow,
                _     => ColRed
            };
            ResRating.Foreground = wpm switch
            {
                >= 60 => ColCyan,
                >= 40 => ColGreen,
                >= 20 => ColYellow,
                _     => ColRed
            };

            HideAll();
            ResultScreen.Visibility = Visibility.Visible;
        }
    }
}
