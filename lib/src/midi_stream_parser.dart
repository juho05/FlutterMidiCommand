import 'dart:typed_data';

/// Length in bytes of the message started by [status], including the status
/// byte. Returns 0 for sysex delimiters, undefined status bytes and data bytes.
int midiMessageLength(int status) {
  switch (status) {
    case 0xF1:
    case 0xF3:
      return 2;
    case 0xF2:
      return 3;
    case 0xF6:
    case 0xF8:
    case 0xFA:
    case 0xFB:
    case 0xFC:
    case 0xFE:
    case 0xFF:
      return 1;
  }
  switch (status & 0xF0) {
    case 0x80:
    case 0x90:
    case 0xA0:
    case 0xB0:
    case 0xE0:
      return 3;
    case 0xC0:
    case 0xD0:
      return 2;
  }
  return 0;
}

/// Splits a raw MIDI byte stream into complete messages.
///
/// Handles running status, real time bytes interleaved with other messages and
/// sysex. A sysex ended by a status byte other than F7 is delivered with F7
/// appended. A sysex longer than [maxSysexLength] is dropped.
class MidiStreamParser {
  MidiStreamParser(this._onMessage, {this.maxSysexLength = 1024 * 1024});

  final void Function(Uint8List message) _onMessage;
  final int maxSysexLength;

  final List<int> _buffer = [];
  int _runningStatus = 0;
  int _expectedLength = 0;
  bool _inSysex = false;

  void add(int byte) {
    if (byte >= 0xF8) {
      if (midiMessageLength(byte) == 1) _onMessage(Uint8List.fromList([byte]));
      return;
    }

    if (_inSysex) {
      if (byte < 0x80) {
        if (_buffer.length < maxSysexLength - 1) {
          _buffer.add(byte);
        } else {
          // Remaining data bytes are dropped because running status is cleared.
          _inSysex = false;
          _buffer.clear();
        }
        return;
      }
      _inSysex = false;
      _buffer.add(0xF7);
      _flush();
      if (byte == 0xF7) return;
    }

    if (byte >= 0x80) {
      _buffer.clear();
      if (byte >= 0xF0) {
        _runningStatus = 0;
        if (byte == 0xF0) {
          _inSysex = true;
          _buffer.add(byte);
          return;
        }
      } else {
        _runningStatus = byte;
      }
      _expectedLength = midiMessageLength(byte);
      if (_expectedLength == 0) return;
      _buffer.add(byte);
      if (_buffer.length == _expectedLength) _flush();
      return;
    }

    if (_buffer.isEmpty) {
      if (_runningStatus == 0) return;
      _buffer.add(_runningStatus);
      _expectedLength = midiMessageLength(_runningStatus);
    }
    _buffer.add(byte);
    if (_buffer.length == _expectedLength) _flush();
  }

  void _flush() {
    final message = Uint8List.fromList(_buffer);
    _buffer.clear();
    _onMessage(message);
  }
}
