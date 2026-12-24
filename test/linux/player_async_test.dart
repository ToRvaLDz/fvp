// The queued Player path against the real libmdk. Skipped unless run through
// test/linux/run.sh.
import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fvp/mdk.dart' as mdk;
import 'package:fvp/src/lib.dart';
import 'package:fvp/src/video_player_mdk.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

Future<void> wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

const exactSeek =
    mdk.SeekFlag(mdk.SeekFlag.fromStart | mdk.SeekFlag.inCache);

Future<int> open(VideoPlayerPlatform platform, String uri) async =>
    (await platform.createWithOptions(VideoCreationOptions(
        dataSource:
            DataSource(sourceType: DataSourceType.network, uri: uri),
        viewType: VideoViewType.textureView)))!;

void main() {
  if (Platform.environment['FVP_LINUX_TEST'] != '1') {
    test('queued player with libmdk', () {}, skip: 'run test/linux/run.sh');
    return;
  }
  TestWidgetsFlutterBinding.ensureInitialized();
  final media = Platform.environment['FVP_TEST_MEDIA']!;
  var texture = 100;
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(const MethodChannel('fvp'), (call) async {
    if (call.method == 'CreateRT') return ++texture;
    return null;
  });

  setUp(() => mdk.Player.debugAsyncCommands = true);

  Future<mdk.Player> playing() async {
    final p = mdk.Player()..media = media;
    expect(await p.prepare(), greaterThanOrEqualTo(0));
    p.state = mdk.PlaybackState.playing;
    await p.pendingCommands;
    return p;
  }

  test('play, pause, volume, rate and dispose cycles', () async {
    for (var i = 0; i < 20; i++) {
      final p = await playing();
      p.playbackRate = 1.5;
      p.volume = 0.5;
      p.state = mdk.PlaybackState.paused;
      if (i.isEven) await p.pendingCommands;
      p.state = mdk.PlaybackState.playing;
      await wait(20);
      final disposed = p.dispose();
      p.state = mdk.PlaybackState.playing; // dropped
      await disposed.timeout(const Duration(seconds: 10));
    }
  });

  test('shared read: one native read for all callers', () async {
    final p = await playing();
    await wait(300);
    final reads = [for (var i = 0; i < 20; i++) p.samplePlayback()];
    expect(p.debugSampleRequests, 1);
    final first = (await Future.wait(reads)).map((s) => s.position).toSet();
    expect(first, hasLength(1));
    await wait(800);
    final second = await p.samplePlayback();
    expect(p.debugSampleRequests, 2);
    expect(second.position, greaterThan(first.single + 400));
    await p.dispose();
  });

  test('a seek while a read is in flight: read again', () async {
    for (var i = 0; i < 10; i++) {
      final p = await playing();
      final read = p.samplePlayback();
      final seeked = p.seek(position: 30000, flags: exactSeek);
      final sample = await read.timeout(const Duration(seconds: 5));
      expect(p.debugSampleRequests, 2);
      expect(sample.position, greaterThanOrEqualTo(29000));
      await seeked.timeout(const Duration(seconds: 5));
      await p.dispose();
    }
  });

  test('dispose releases the waiting readers at once', () async {
    final p = await playing();
    await wait(100);
    final last = await p.samplePlayback();
    mdk.PlaybackSample? got;
    p.state = mdk.PlaybackState.paused;
    unawaited(p.samplePlayback().then((s) => got = s));
    final disposed = p.dispose();
    // Before any port message can arrive.
    await Future<void>.microtask(() {});
    expect(got?.position, last.position);
    expect((await p.samplePlayback()).position, last.position);
    await disposed.timeout(const Duration(seconds: 10));
  });

  test('dropped command: completed, the last sample is kept', () async {
    final p = await playing();
    await wait(100);
    final last = await p.samplePlayback();
    final serial = p.sampleSerial;
    // Delete behind the back of the player: the wrapper goes first, as in
    // dispose(), then every later command of this handle is dropped.
    Libfvp.unregisterPort(p.nativeHandle);
    final deleted = Completer<void>();
    final port = RawReceivePort();
    port.handler = (_) {
      port.close();
      deleted.complete();
    };
    Libfvp.asyncDelete(
        p.nativeHandle, NativeApi.postCObject.cast(), port.sendPort.nativePort);
    await deleted.future.timeout(const Duration(seconds: 10));

    final sample =
        await p.samplePlayback().timeout(const Duration(seconds: 5));
    expect(sample.position, last.position);
    expect(p.sampleSerial, serial);
    p.state = mdk.PlaybackState.paused;
    await p.pendingCommands.timeout(const Duration(seconds: 5));
    await p.dispose().timeout(const Duration(seconds: 5));
  });

  test('platform: one bufferingUpdate per native read', () async {
    MdkVideoPlayerPlatform.registerVideoPlayerPlatformsWith();
    final platform = VideoPlayerPlatform.instance as MdkVideoPlayerPlatform;
    final id = await open(platform, media);
    var updates = 0;
    final sub = platform.videoEventsFor(id).listen((e) {
      if (e.eventType == VideoEventType.bufferingUpdate) ++updates;
    });
    final player = platform.debugPlayer(id)!;
    await platform.play(id);
    await platform.setPlaybackSpeed(id, 1.0);
    for (var i = 0; i < 5; i++) {
      final paused = platform.pause(id);
      final ticks = [for (var t = 0; t < 10; t++) platform.getPosition(id)];
      await Future.wait([paused, ...ticks]);
      await platform.play(id);
    }
    await wait(300);
    expect(player.debugSampleRequests, lessThan(20));
    expect(updates, player.sampleSerial);
    await sub.cancel();
    await platform.dispose(id);
  });

  test('platform: getPosition and dispose with reads in flight', () async {
    final platform = VideoPlayerPlatform.instance;
    for (var i = 0; i < 10; i++) {
      final id = await open(platform, media);
      final errors = <Object>[];
      final sub =
          platform.videoEventsFor(id).listen((_) {}, onError: errors.add);
      await platform.play(id);
      await platform.setPlaybackSpeed(id, 2.0);
      await wait(100);
      final a = await platform.getPosition(id);
      await wait(400);
      final b = await platform.getPosition(id);
      expect(b.inMilliseconds, greaterThan(a.inMilliseconds + 500));
      final racing = platform.getPosition(id);
      await platform.seekTo(id, const Duration(seconds: 20));
      expect((await racing).inSeconds, greaterThanOrEqualTo(19));
      final paused = platform.pause(id);
      final pending = platform.getPosition(id);
      if (i.isEven) await sub.cancel();
      await platform.dispose(id).timeout(const Duration(seconds: 10));
      await Future.wait([paused, pending]).timeout(const Duration(seconds: 1));
      expect(errors, isEmpty);
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('live seek: no seek once the player is disposed', () async {
    final platform = VideoPlayerPlatform.instance as MdkVideoPlayerPlatform;
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    await socket.close();
    final server = await Process.start('ffmpeg', [
      '-loglevel', 'quiet', '-re', //
      '-f', 'lavfi', '-i', 'testsrc=size=320x240:rate=25',
      '-f', 'lavfi', '-i', 'anullsrc=r=48000:cl=stereo',
      '-c:v', 'libx264', '-preset', 'ultrafast', '-tune', 'zerolatency',
      '-g', '25', '-c:a', 'aac', '-t', '60',
      '-f', 'mpegts', 'tcp://127.0.0.1:$port?listen=1',
    ]);
    addTearDown(server.kill);
    await wait(1000);
    final id = await open(platform, 'tcp://127.0.0.1:$port');
    expect(id, greaterThan(0));
    final sub = platform.videoEventsFor(id).listen((_) {});
    expect(platform.isLive(id), isTrue);
    final player = platform.debugPlayer(id)!;
    await platform.play(id);
    await wait(1000);
    // Paused, so that data piles up ahead of the position.
    await platform.pause(id);
    await wait(2000);

    Future<Duration> inRange() async {
      final s = await player.samplePlayback();
      expect(s.buffered, greaterThan(500), reason: 'no range to seek in');
      return Duration(milliseconds: s.position + s.buffered ~/ 2);
    }

    // Control: this target does reach Player.seek.
    final seeks = player.debugSeekCount;
    await platform.seekTo(id, await inRange());
    expect(player.debugSeekCount, seeks + 1);

    await wait(1000);
    final target = await inRange();
    final seeking = platform.seekTo(id, target);
    final disposed = platform.dispose(id);
    await Future.wait([seeking, disposed])
        .timeout(const Duration(seconds: 10));
    expect(player.debugSeekCount, seeks + 1);
    await sub.cancel();
  }, timeout: const Timeout(Duration(minutes: 2)));
}
