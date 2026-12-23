# ChromaSDR Interface Design

## Structure

- Use one full-height split divider for both the native title bar and workspace. Align the toolbar’s lower edge across the sidebar and the active pane. Keep the divider on the same grid as the sidebar when resized or reopened.
- Align the Workspace heading and the pane mode selector in matching 40 pt rows directly below the title bar. Keep layout, source actions, pane navigation and bookmarks in the sidebar.
- Group the tuning step, four chevrons and MHz unit with the frequency field. Keep **Analysis**, **Processing** and **Decoders** in the receiver controls.
- Use the footer for the selected pane’s operating state, relevant parameters, speaker source and alerts. Show live measurements only when current.
- Center content prioritizes spectrum and waterfall; controls sit below or in a collapsible inspector.
- A pane starts in Receiver mode. Switch the pane to Transmitter in place, with compatible radio selection and clear device availability. Present SSTV and other signal tools where users choose how to receive a signal.
- Show hardware diagnostics and recovery actions in context. Keep playback and remote connections accessible when local discovery returns no radios.

## Visual Language

- System font stack and SF Symbols.
- Semantic backgrounds, labels, and accent color for light/dark appearance.
- 8-point spacing grid, 8–12 px corner radii, subtle separators.
- Spectrum uses a perceptually ordered dark-to-bright palette with a fixed dBFS scale.
- Waterfall retains history without obscuring the live trace or tuned frequency.

## Primary Interactions

| Action | Shortcut |
|---|---|
| Start/stop receiver | Space |
| Show or hide the sidebar | ⌃⌘S |
| Hold to Talk in microphone mode | Hold Space with the button focused |
| Refresh devices | ⌘R |
| Focus frequency | ⌘F |
| Tune one step | ↑ or → to increase, ↓ or ← to decrease |
| Tune ten steps | ⇧ plus an arrow key |
| Toggle Analysis or Processing | ⌃⌘A or ⌃⌘P |
| Switch to Transmitter or Receiver | ⌃⌘T or ⌃⌘R |
| Add bookmark | ⌘B |
| Preferences | ⌘, |
| Close window | ⌘W |

- Click or drag the spectrum to tune.
- Frequency entry accepts `100M`, `145.500 MHz`, and plain values in the selected unit.
- Device changes stop the old stream before opening the new one.
- Scan and capture actions always show an explicit active state and stop control.

## Feedback

- Immediate visual response for tuning, start/stop, scan, and capture.
- Non-blocking error banners with a recovery action.
- Empty states explain the next useful action.
- Numeric readouts use tabular monospaced digits where alignment matters.
