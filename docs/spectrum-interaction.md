# Explore the spectrum

Move the pointer over the cyan trace to read a frequency in MHz and the power of its FFT bin in dBFS. The white dot follows that bin. Moving down into the waterfall keeps the frequency readout and hides the live power reading. New rows appear at the top. The colors run from dark blue for weak signals through cyan to yellow and orange for the strongest signals.

## Tune a signal

- Click the plot to retune the receiver center. Linked tuning also updates compatible panes.
- Option-click to move only the selected VFO. The amber line marks the selected channel and the mint line marks the other channel when present.
- Right-click a frequency to choose **Tune Selected VFO** or **Tune Receiver**. The menu shows the frequency under the pointer.
- Purple dots mark saved frequencies. In **Analysis**, use **Save Reference Trace** during reception to overlay an orange trace at its original frequencies.

## Compare two frequencies

Right-click the trace or waterfall and choose **Set Marker A** or **Set Marker B**. The plot shows the live FFT bin level at each frequency. These markers stay at their original RF frequencies when you tune, zoom or pan. Switching sources clears them.

Open **Markers** (the crosshair button in a narrow pane) to enter a frequency in MHz and choose **Set A** or **Set B**. **At VFO** places a marker on the selected channel. **At Peak** places it on the strongest visible bin once. Zoom first to isolate a signal. **Tune VFO** moves the selected channel to the marker without changing the receiver center.

**B − A** shows the signed frequency difference in Hz and the live level difference in dB. A saved reference adds a comparison at each marker when its center, sample rate, FFT size and resolution bandwidth match the live spectrum. Levels are in dBFS per bin. The live reading disappears outside the sampled band or when reception stops.

To check a burst, place a marker first and choose **Reset Max**. Each marker holds its highest displayed level and the local time the display received that frame, even with the popover closed. The display receives up to about 20 frames per second and can miss short bursts. Spectrum averaging and peak hold affect these readings. Reset before comparing a new run or a different gain setting.

## Change the view

Scroll over the plot to zoom around the pointer. The magnifying glass buttons zoom around the middle. Drag a zoomed plot to pan or use the chevrons to move by a quarter of the visible span. The reset button restores the full sampled bandwidth.

Open **Range** and choose **Fit Signal** to set the floor and ceiling from the visible bins once. The scale stays fixed as the signal changes. Adjust either slider manually or use **Reset** for the default range of −112 to −18 dBFS. Switching receivers restores the default range and full bandwidth. These adjustments affect only the display.

Turn **Waterfall** off to use the full plot for the trace. The trash button clears waterfall history. The Canvas fallback shows the trace and frequency readout when Metal is unavailable.
