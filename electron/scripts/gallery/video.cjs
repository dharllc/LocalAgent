'use strict';

// A video for the gallery to show where the video tool's would be: two seconds of the
// gallery's red kite bobbing over a beach (picture.cjs), 832 by 480 pixels at 24 frames a
// second, H.264 in a fragmented MP4, as the app's MP4 writer makes one but without the sound
// track the video model's videos have. The packaged tests play the same file. No model made it: it was drawn with ffmpeg's `geq`
// filter from the scene in picture.cjs, encoded with libx264 (High profile, no B-frames,
// `-movflags +frag_keyframe+empty_moov+default_base_moof`), and stripped of its metadata
// and of the encoder's note of itself (`-map_metadata -1 -fflags +bitexact
// -bsf:v filter_units=remove_types=6`). It is kept as it is, at 14 KB.
const fs = require('node:fs');
const path = require('node:path');

const file = path.join(__dirname, '../../tests/fixtures/kite.mp4');
const size = { width: 832, height: 480, seconds: 49 / 24 };

/** A generated video as the app describes it in a tool row, and as `toolVideo` answers for it. */
function clip(id) {
  return {
    row: { id, label: 'Generated video', ...size, hidden: false },
    full: () => ({
      id,
      label: 'Generated video',
      ...size,
      video: 'data:video/mp4;base64,' + fs.readFileSync(file).toString('base64'),
    }),
  };
}

module.exports = { clip, file, size };
