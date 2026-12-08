# Metadata schema

This document defines what every MetaEdit app shows and writes. The three apps implement it with
different libraries; the behaviour must be the same. A change in behaviour starts here.

## Field model

A file is described by a list of fields. Each field has:

- `key`: stable identifier in lower camel case (`title`, `albumArtist`, `whereFrom`).
- `group`: the editor section that shows it (see below).
- `kind`: `text`, `multiline`, `integer`, `boolean`, `date`, `list` (ordered strings, edited comma separated),
  `lines` (ordered strings edited one per line, for items that may contain commas, such as URLs), `image` (a picture: MIME type, size, a digest for comparing and a thumbnail for display;
  the bytes stay in the file until they are exported or copied to other files), `block` (a binary record that can only be kept or removed as a whole).
  An `integer` field accepts only a whole number (or nothing); other input is marked and not staged.
- `writable`: whether the provider can write it back. Read-only fields live in the Technical group.
- `value`: present or absent. Absent means "no such tag in the file". An empty string is never stored:
  saving an empty field removes the tag.

Fields come from providers. A provider owns one metadata container: ID3v2, Vorbis comments, MP4 atoms,
Exif/IPTC/XMP, PDF Info, filesystem attributes. Several providers can serve one file: a JPEG gets
`image` + `file`, an MP3 gets `audio` + `file`.

## Groups

| Group | Title in UI | Contents |
|---|---|---|
| `general` | General | Normalized fields that exist in most containers, mapped per format below. |
| `audio` | Audio | Audio-only fields: lyrics, BPM, publisher, ISRC, compilation, grouping. |
| `photo` | Photo | Exif / IPTC / XMP fields: headline, credit, location, GPS, rating, label, date taken. |
| `video` | Video | QuickTime / MP4 fields: show, episode, long description, location, creation date. |
| `document` | Document | PDF Info, Office core properties, EPUB OPF. |
| `file` | File | Filesystem attributes available for any file. |
| `credentials` | Content Credentials | The signed origin record (C2PA) of a file, see below. |
| `technical` | Technical | Read-only facts: duration, bitrate, codec, dimensions, camera, page count, size, type. |
| `raw` | All tags | Every tag of every container as the library sees it: ID3 frame ids, Vorbis keys, MP4 atoms, Exif/XMP names, fields nested in XMP structures, PNG text chunks, JPEG comments and binary blocks. Arbitrary tags can be added and removed here. |

The editor shows a preview, then General, then the format groups that apply, then File, Content Credentials, then Technical and All tags collapsed.

## Preview

The editor shows what the selection is, using the thumbnail the platform generates for the file type: the picture,
the first page of a document, a video frame, a cover. One selected file gets a large preview; several get a
scrolling strip with names. Rows of the file list show a small thumbnail. Without a thumbnail the file icon is shown.

## Fields per file type

A file belongs to one category, decided by its type: audio, video, image or other. The category decides which
General fields and which format groups the file gets, and how some General fields are labelled. A tag that the
category does not offer is still shown and editable in All tags.

| Category | Files | General fields | Groups |
|---|---|---|---|
| audio | MP3, FLAC, OGG, Opus, M4A, WAV, AIFF, APE, WMA, MKA, ... | title, artist, album, albumArtist, date, genre, track, disc, composer, comment, copyright, cover | Audio |
| video | MP4, M4V, 3GP, MKV, WebM | title, artist, date, genre, comment, description, copyright, cover | Video (MP4 family only) |
| image | everything ImageIO / Exiv2 / the platform reads | title, artist, date, description, keywords, copyright, rating | Photo |
| other | anything else | none | |

Every category gets the File group, Technical and All tags.

Labels that depend on the category:

| key | audio | video | image |
|---|---|---|---|
| artist | Artist | Author | Author |
| date | Year | Date | Date created |

General fields keep one key across categories, so a selection of an MP3 and a JPEG still edits one row. When
the selected files label a field differently, the row shows the labels joined with " / ", e.g. "Artist / Author".

## General fields and per-format mapping

An empty cell means the format has no standard place for the field; the field is not offered for such files.

| key | kind | ID3v2 | Vorbis (FLAC, OGG, Opus) | MP4 / M4A / M4V | APEv2 | RIFF INFO (WAV, AVI) | ASF (WMA) | Images: Exif / IPTC / XMP | PDF Info / XMP |
|---|---|---|---|---|---|---|---|---|---|
| title | text | TIT2 | TITLE | ©nam | Title | INAM | Title | dc:title; IPTC ObjectName | Title; dc:title |
| artist | text | TPE1 | ARTIST | ©ART | Artist | IART | Author | Exif Artist; dc:creator; IPTC By-line | Author; dc:creator |
| albumArtist | text | TPE2 | ALBUMARTIST | aART | Album Artist | | WM/AlbumArtist | | |
| album | text | TALB | ALBUM | ©alb | Album | IPRD | WM/AlbumTitle | | |
| date | text | TDRC (2.4) / TYER (2.3) | DATE | ©day | Year | ICRD | WM/Year | Exif DateTimeOriginal; photoshop:DateCreated; IPTC DateCreated | CreationDate; xmp:CreateDate |
| genre | text | TCON | GENRE | ©gen | Genre | IGNR | WM/Genre | | |
| track | text, `n` or `n/total` | TRCK | TRACKNUMBER + TRACKTOTAL | trkn | Track | ITRK | WM/TrackNumber | | |
| disc | text, `n` or `n/total` | TPOS | DISCNUMBER + DISCTOTAL | disk | Disc | | WM/PartOfSet | | |
| composer | text | TCOM | COMPOSER | ©wrt | Composer | IMUS | WM/Composer | | |
| comment | multiline | COMM | COMMENT | ©cmt | Comment | ICMT | Description | Exif UserComment | |
| description | multiline | | DESCRIPTION | desc | | ISBJ | | dc:description; IPTC Caption-Abstract; Exif ImageDescription | Subject; dc:description |
| keywords | list | TXXX:KEYWORDS | KEYWORDS | keyw | Keywords | IKEY | WM/Category | IPTC Keywords; dc:subject | Keywords; dc:subject |
| copyright | text | TCOP | COPYRIGHT | cprt | Copyright | ICOP | Copyright | Exif Copyright; dc:rights; IPTC CopyrightNotice | dc:rights |
| rating | integer 0..5 | POPM | RATING | | | | WM/SharedUserRating | xmp:Rating | |
| cover | image | APIC | METADATA_BLOCK_PICTURE | covr | Cover Art (Front) | | WM/Picture | | |

Notes:

- Libraries with a unified property map (TagLib, mutagen Easy interfaces) already do most of this mapping.
  The table is the contract for what the user sees, whatever the library does underneath.
- `date` is free text. Audio formats store a year or ISO date; Exif stores `YYYY:MM:DD HH:MM:SS`, XMP stores
  ISO 8601. The provider converts between the user-facing ISO form and the storage form.
- `rating`: POPM stores 0..255, mapped to stars with the common thresholds (1 = 1..63, 2 = 64..127, 3 = 128..195,
  4 = 196..254, 5 = 255). WM/SharedUserRating stores 0..99.
- `track` and `disc` are shown as entered. The provider splits `n/total` into separate tags where the format wants that.
- Where Exif, IPTC and XMP carry the same field, writing updates all of them; reading prefers XMP, then IPTC, then Exif.

## Audio group

| key | kind | ID3v2 | Vorbis | MP4 | APEv2 | ASF |
|---|---|---|---|---|---|---|
| lyrics | multiline | USLT | LYRICS | ©lyr | Lyrics | WM/Lyrics |
| bpm | integer | TBPM | BPM | tmpo | BPM | WM/BeatsPerMinute |
| publisher | text | TPUB | ORGANIZATION | ----:com.apple.iTunes:LABEL | Publisher | WM/Publisher |
| isrc | text | TSRC | ISRC | ----:com.apple.iTunes:ISRC | ISRC | WM/ISRC |
| encodedBy | text | TENC | ENCODEDBY | ©too (read-only) | EncodedBy | WM/EncodedBy |
| compilation | boolean | TCMP | COMPILATION | cpil | Compilation | WM/IsCompilation |
| grouping | text | GRP1, TIT1 | GROUPING | ©grp | Grouping | WM/ContentGroupDescription |

## Photo group (images)

| key | kind | Exif | IPTC IIM | XMP |
|---|---|---|---|---|
| headline | text | | Headline (2:105) | photoshop:Headline |
| credit | text | | Credit (2:110) | photoshop:Credit |
| source | text | | Source (2:115) | photoshop:Source |
| city | text | | City (2:90) | photoshop:City |
| state | text | | Province-State (2:95) | photoshop:State |
| country | text | | Country-PrimaryLocationName (2:101) | photoshop:Country |
| label | text | | | xmp:Label |
| dateTaken | date | DateTimeOriginal + SubSecTimeOriginal | DateCreated + TimeCreated | photoshop:DateCreated |
| software | text | Software | | xmp:CreatorTool |
| userComment | multiline | UserComment | | exif:UserComment |
| gpsLatitude | text, decimal degrees | GPSLatitude + GPSLatitudeRef | | exif:GPSLatitude |
| gpsLongitude | text, decimal degrees | GPSLongitude + GPSLongitudeRef | | exif:GPSLongitude |
| gpsAltitude | text, metres | GPSAltitude + GPSAltitudeRef | | exif:GPSAltitude |
| orientation | integer 1..8 | Orientation | | tiff:Orientation |

Camera make, model, lens, exposure, ISO, focal length, dimensions and colour profile are shown read-only in
Technical. They stay editable in All tags.

## Video group (MP4, M4V, MOV, 3GP)

The General `description` of an MP4 video is the `desc` atom (TagLib calls it PODCASTDESC); Matroska uses DESCRIPTION.

| key | kind | MP4 ilst | QuickTime keys / udta |
|---|---|---|---|
| show | text | tvsh | |
| season | integer | tvsn | |
| episode | integer | tves | |
| episodeId | text | tven | |
| network | text | tvnn | |
| longDescription | multiline | ldes (planned) | com.apple.quicktime.description |
| mediaKind | text | stik (planned) | |
| location | text, ISO 6709 | | ©xyz; com.apple.quicktime.location.ISO6709 |
| creationDate | date | | com.apple.quicktime.creationdate |
| cameraMake | text | | com.apple.quicktime.make |
| cameraModel | text | | com.apple.quicktime.model |
| software | text (planned) | ©too (ENCODING in All tags) | udta ©swr; com.apple.quicktime.software |

Planned: show and edit the application that wrote a video. MOV keeps it in `udta ©swr`, which TagLib does not
read; Matroska keeps it in `Segment/Info/WritingApp` and `MuxingApp`, outside the tags. A longer value grows the box
or element, so a MOV needs its chunk offsets (`stco`/`co64`) moved and a Matroska file its `SeekHead` and `Cues`
positions; until a writer does that, test it on real files from several cameras and tools before turning it on.

MKV is read-only until a Matroska writer is available on the platform (mkvpropedit when installed).

## Document group

| key | kind | PDF Info | XMP | Office core.xml | EPUB OPF |
|---|---|---|---|---|---|
| title | text | Title | dc:title | dc:title | dc:title |
| author | text | Author | dc:creator | dc:creator | dc:creator |
| subject | text | Subject | dc:description | dc:subject | dc:description |
| keywords | list | Keywords | pdf:Keywords; dc:subject | cp:keywords | dc:subject |
| creatorTool | text | Creator | xmp:CreatorTool | Application (app.xml); OpenDocument meta:generator | |
| producer | text, PDF only | Producer | pdf:Producer | | |
| created | date | CreationDate | xmp:CreateDate | dcterms:created | |
| modified | date | ModDate | xmp:ModifyDate | dcterms:modified | dcterms:modified |
| language | text | | dc:language | dc:language | dc:language |
| publisher | text | | | | dc:publisher |
| identifier | text | | | | dc:identifier |

Implemented for PDF, Word, Excel, PowerPoint and OpenDocument: title, author, subject, keywords and creatorTool
(the application) are writable, and producer in PDF; the rest is read only. Markdown front matter (title, date, tags) is a candidate for a later provider.

## File group (every file)

| key | kind | macOS | Linux | Windows |
|---|---|---|---|---|
| name | text | rename | rename | rename |
| created | date | creationDate | not writable on most filesystems | creation time |
| modified | date | contentModificationDate | mtime | last write time |
| tags | list | Finder tags, `com.apple.metadata:_kMDItemUserTags` | `user.xdg.tags` | |
| comment | multiline | Finder comment, `com.apple.metadata:kMDItemFinderComment` | `user.xdg.comment` | |
| whereFrom | lines | `com.apple.metadata:kMDItemWhereFroms`, shown by Finder as "Where from" | `user.xdg.origin.url` | `Zone.Identifier` stream, HostUrl |

`name` is only editable with a single file selected. Technical shows path, size and type.

## Content Credentials (C2PA)

A signed origin record: who created the file and how. It is not Exif, IPTC or XMP. It lives in a JUMBF box (JPEG
APP11, PNG `caBX`) holding CBOR and JSON values, so platform image libraries do not show it. JPEG and PNG are
supported; other containers that can carry C2PA (HEIC, WebP, TIFF, MP4, PDF) are not read yet.

Every text, number and boolean value in the claim and the assertions of each manifest is a field, labelled
`assertion: path`, such as `c2pa.actions.v2: actions[0].softwareAgent.name`. A manifest other than the active one is
prefixed `#2`, `#3`. Hashes, signatures and thumbnails have no field; they go when the whole record is removed.
Removing the last value of a map or an array removes it too.

The header of the group has a Remove Signature Data command. It removes the whole record, including what has no
field, and nothing else: other metadata stays. While that removal is staged the values of the record show as empty
and cannot be edited, and the same place offers Revert.

The signature covers the record and the bytes of the file. The app does not re-sign, so editing the record or
anything else embedded in the file makes the signature invalid. The record itself is kept and still shows its
history. Fields that do this carry a mark, and the editor warns while such a change is staged. The File group is
exempt: names, dates and extended attributes are outside the signed bytes.

## Clearing metadata

The Clear Metadata command opens one dialog with two questions, for sending a file without private data.

What to remove:

| Preset | Removes |
|---|---|
| Everything | Everything in the table below. |
| Location only | GPS in images, location in MP4 and QuickTime movies, GPS values of a C2PA record. |
| Everything except authorship | The same as Everything, then writes back the author and the copyright. |
| Signature only | The C2PA record. |

Where to save it:

- A clean copy, the default: the copy goes to a folder the user picks and is shown in the file manager; the original
  stays as it is. A copy that could not be cleaned is deleted, never left behind.
- The original: written at once after the dialog, together with other unsaved changes of that file. The dialog says this
  cannot be undone.

What Everything removes:

| Files | Removed | Kept |
|---|---|---|
| JPEG | Exif with GPS, maker notes and thumbnails, XMP, IPTC, C2PA, comments, other APP blocks, pictures after the main one (MPF, gain maps) | JFIF, ICC profile, Adobe colour transform, orientation |
| PNG | text chunks, Exif, XMP, C2PA, `tIME`, unknown ancillary chunks, data after the end | chunks that affect rendering, orientation |
| HEIC, HEIF | Exif and XMP items and top-level `uuid` boxes, overwritten with zeros; the write fails if anything identifying remains | image data and rotation |
| audio and video TagLib can write | all tags and pictures | |
| MP4 family and MOV | also `udta` and `meta` boxes, overwritten with zeros, and the dates of the movie and its tracks | timed metadata tracks inside the media data |
| PDF | Info dictionary and XMP; the file is written anew by the platform, and the write fails if anything remains | pages, links and annotations; Producer and creation date name the platform and the moment of cleaning. Embedded images keep their own metadata, annotations keep their authors |
| Word, Excel, PowerPoint | `docProps`: core and app properties emptied, custom properties and the thumbnail removed | the document, including comments and tracked changes with their authors |
| OpenDocument | `meta.xml` emptied | the document |
| any file | Finder tags, Finder comment, "where from" | name and dates, which the file system needs |

Any other file is not cleaned completely: encrypted PDF, TIFF (ImageIO keeps camera tags), GIF, WebP and formats that
are read only. It loses its file attributes and the fields that can be written, and the dialog names these files before
anything is written. A format joins the table above only once a test proves the result clean.

## Privacy marks

A row of the file list shows small marks for what the file gives away: location, camera or device, author, AI-generated,
signed origin record. Each mark explains itself in a tooltip and disappears once that data is gone. A file with a
location also shows its coordinates under the preview. The map is loaded only on request, because loading it tells the
map service where the file was made.

## Names and tags

Rename from Tags and Tags from Name share one dialog and one pattern, such as `{artist} - {title}`, with a live preview
of every selected file. The file extension is never part of the pattern. The result is staged like any edit. A file
that lacks a value, whose name does not match, or whose new name is taken is marked in the preview and left alone.

## Shifting dates

Shift Dates moves the date taken of the selected images and videos by days, hours and minutes, for a camera set to the
wrong time zone. It updates every date field of the same moment that the file holds, and keeps their format. Dates
without a time, such as a year alone, are left alone. The result is staged like any edit.

## File manager integration

The platform file manager offers Create Clean Copy for selected files. It makes a copy next to each original, with
everything removed, named `photo (clean).jpg`, and selects the copies.

## Keeping the original

The first rule of the app: a file is never lost or damaged because of it, and the user can always get the original back.

Before existing data in a file first changes, the app keeps the original next to it: `photo.jpg` is saved, and
`photo-original.jpg` holds what it was, with its attributes and dates. There is no setting to turn this off.

- Existing data means the content of the file, and also Finder tags, comment, "where from" and dates that already have
  a value. Filling an empty attribute or renaming makes no copy: nothing is lost, and a name can always be changed back.
- A copy is made once and never overwritten, so it stays the oldest version, whatever is saved later.
- The app marks its copies with an extended attribute. A file that merely has such a name is left alone and never used
  for restoring; the copy then gets the next free name, `photo-original 2.jpg`.
- If the copy cannot be made, or differs from the file, the save fails and the file stays as it was.
- Renaming a file renames its copy too, so the two stay together.
- A clean copy makes no copy of its own, because its original is not touched.
- Adding a folder skips the app's copies, so they are not edited by accident. They can still be added one by one.
- Clearing the original keeps a copy too, and that copy still holds the private data. The dialog says so.

Every save that changes the content also takes a safety copy, hidden and removed afterwards, and checks the result:

- the file can still be read by every provider;
- the dimensions, duration, sample rate and channels are the same;
- an image still decodes to the same pixels.

If the write fails or the check does not pass, the safety copy goes back in place of the file and the error is reported.
The file is then exactly what it was before that save.

Restore Original puts the kept copy back in place of the file, for the selected files that have one. The file keeps its
current name and gets back the content, attributes and dates of the copy. The copy is used up, and unsaved changes are
dropped, so the app asks first.

The current version is not lost: it goes to the Trash as `photo-before-restore.jpg`, the way the platform handles any
file it replaces. A copy is made before anything changes, so a file of that name exists at every moment. On a volume
without a Trash, such as a network share, `photo-before-restore.jpg` stays next to the file. If that copy cannot be
made, the restore fails and the file stays as it is.

Remove Original Copies sends the copies of the selected files to the Trash, once the user is happy with the result. It
asks first and removes only copies the app made.

## Write rules

1. Never re-encode or recompress. Only metadata blocks are rewritten; the payload is copied byte for byte or left in place.
2. Preserve what is not understood: unknown tags, other containers in the same file, resource forks, extended attributes.
3. The modification time is restored after a write unless the user turned off "Preserve modification date".
   The `created` and `modified` fields edited explicitly are the exception.
4. An empty value removes the tag. Lists are written in order; an empty list removes the tag.
5. MP3: write ID3v2.4 with UTF-8 by default; a setting offers ID3v2.3 with UTF-16 for old players and Windows Explorer.
   ID3v1, when present, is kept in sync.
6. Images: write XMP and Exif together; keep IPTC IIM in sync when the platform library can; never drop the ICC profile or the thumbnail.
7. Write to a temporary file in the same directory and replace atomically when the library does not edit in place;
   carry over extended attributes, permissions and creation date.
8. After a write, re-read the file and show what is actually stored.
9. Any error leaves the original file untouched and is reported per file; other files in the batch continue.
10. The original is kept before the first change to its content; see "Keeping the original".
