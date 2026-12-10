import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

import '../app_state.dart';
import '../core/constants.dart';
import 'viewer/channels.dart';

// Quick things to do to a device without opening its screen.

/// Sends [line] to [p]'s control channel and waits until the device has taken it (its
/// answer to a ping sent right after: lines are handled in order). Throws when [p]
/// can't be reached.
Future<void> sendControlLine(PeerView p, String line) async {
  final app = AppState.instance;
  await app.prepare(p.id);
  final ch = await ViewerChannel.open(
    ProxyTarget(port: app.proxyPort, token: app.proxyToken, device: p.id, route: app.routeFor(p.id)),
    Ch.control,
    {'quick': true}, // no input: the device needn't ask or show a session for it
  );
  try {
    final taken = lines(ch.stream).firstWhere((l) => l.startsWith('PONG:')).timeout(const Duration(seconds: 10));
    ch.send(line);
    ch.send('PING:0');
    await taken;
  } finally {
    ch.close();
  }
}

/// "Find my phone": rings [p] for 20 s, even when it's on silent (or stops it).
Future<void> ringDevice(PeerView p, {bool on = true}) => sendControlLine(p, on ? 'RING:on' : 'RING:off');

/// Hands [p] the text on this device's clipboard. False when there's no text to send.
Future<bool> sendClipboard(PeerView p) async {
  final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
  if (text == null || text.isEmpty) return false;
  await sendText(p, text);
  return true;
}

/// Puts [text] on [p]'s clipboard (a link shared from another app, say).
Future<void> sendText(PeerView p, String text) => sendControlLine(p, 'CLIP:${base64Encode(utf8.encode(text))}');
