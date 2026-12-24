import 'dart:math';

import 'package:flame/components.dart';
import 'package:flame_test/flame_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tech_world/flame/components/dreamfinder_component.dart';
import 'package:tech_world/flame/components/barriers_component.dart';
import 'package:tech_world/flame/components/path_component.dart';
import 'package:tech_world/flame/shared/dreamfinder_state.dart';
import 'package:tech_world/flame/shared/dreamfinder_territory.dart';
import 'package:tech_world/flame/tech_world_game.dart';

class TestGameWithDreamfinder extends TechWorldGame {
  TestGameWithDreamfinder() : super(world: World());

  @override
  Future<void> onLoad() async {
    // Mock images: dreamfinder sheet is 512x192 (3 rows of 64px)
    images.add('dreamfinder_bot_sheet.png', await generateImage(512, 192));
    camera.viewfinder.anchor = Anchor.center;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('DreamfinderComponent', () {
    late PathComponent pathComponent;

    setUp(() {
      final barriers = BarriersComponent(barriers: []);
      pathComponent = PathComponent(barriers: barriers);
    });

    testWithGame<TestGameWithDreamfinder>(
      'spawns in working state',
      TestGameWithDreamfinder.new,
      (game) async {
        final df = DreamfinderComponent(
          position: Vector2(256, 160),
          id: 'bot-dreamfinder',
          displayName: 'Dreamfinder',
          pathComponent: pathComponent,
        );

        await game.world.add(pathComponent);
        await game.world.add(df);
        await game.ready();

        expect(df.isMounted, isTrue);
        expect(df.current, equals(DreamfinderState.working));
        expect(df.playing, isTrue);
      },
    );

    testWithGame<TestGameWithDreamfinder>(
      'spawns at specified position (away from player spawn)',
      TestGameWithDreamfinder.new,
      (game) async {
        // Dreamfinder should spawn at a different position than (0,0)
        final spawnPos = Vector2(256, 160);
        final df = DreamfinderComponent(
          position: spawnPos,
          id: 'bot-dreamfinder',
          displayName: 'Dreamfinder',
          pathComponent: pathComponent,
        );

        await game.world.add(pathComponent);
        await game.world.add(df);
        await game.ready();

        expect(df.position.x, equals(256));
        expect(df.position.y, equals(160));
      },
    );

    testWithGame<TestGameWithDreamfinder>(
      'noticePlayer transitions to surprised state',
      TestGameWithDreamfinder.new,
      (game) async {
        final df = DreamfinderComponent(
          position: Vector2(256, 160),
          id: 'bot-dreamfinder',
          displayName: 'Dreamfinder',
          pathComponent: pathComponent,
        );

        await game.world.add(pathComponent);
        await game.world.add(df);
        await game.ready();

        // Initially working
        expect(df.current, equals(DreamfinderState.working));

        // Player arrives
        df.noticePlayer(Vector2(800, 800));

        expect(df.current, equals(DreamfinderState.surprised));
        expect(df.playing, isTrue);
      },
    );

    testWithGame<TestGameWithDreamfinder>(
      'noticePlayer only reacts to first human',
      TestGameWithDreamfinder.new,
      (game) async {
        final df = DreamfinderComponent(
          position: Vector2(256, 160),
          id: 'bot-dreamfinder',
          displayName: 'Dreamfinder',
          pathComponent: pathComponent,
        );

        await game.world.add(pathComponent);
        await game.world.add(df);
        await game.ready();

        // First player triggers surprise
        df.noticePlayer(Vector2(800, 800));
        expect(df.current, equals(DreamfinderState.surprised));

        // Advance past surprise animation
        game.update(2.0);

        // Second player should NOT re-trigger surprise
        final stateBefore = df.current;
        df.noticePlayer(Vector2(400, 400));
        expect(df.current, equals(stateBefore));
      },
    );

    testWithGame<TestGameWithDreamfinder>(
      'moveFromServer overrides autonomous behavior',
      TestGameWithDreamfinder.new,
      (game) async {
        final df = DreamfinderComponent(
          position: Vector2(256, 160),
          id: 'bot-dreamfinder',
          displayName: 'Dreamfinder',
          pathComponent: pathComponent,
        );

        await game.world.add(pathComponent);
        await game.world.add(df);
        await game.ready();

        // Server sends a position update — should work regardless of state
        df.moveFromServer(
          [],
          [Vector2(320, 320)],
        );

        expect(df.position, equals(Vector2(320, 320)));
      },
    );

    testWithGame<TestGameWithDreamfinder>(
      'miniGridPosition reflects current position',
      TestGameWithDreamfinder.new,
      (game) async {
        final df = DreamfinderComponent(
          position: Vector2(256, 160), // grid (8, 5)
          id: 'bot-dreamfinder',
          displayName: 'Dreamfinder',
          pathComponent: pathComponent,
        );

        await game.world.add(pathComponent);
        await game.world.add(df);
        await game.ready();

        expect(df.miniGridPosition.x, equals(8));
        expect(df.miniGridPosition.y, equals(5));
      },
    );

    // -----------------------------------------------------------------------
    // Wandering loop
    // -----------------------------------------------------------------------

    testWithGame<TestGameWithDreamfinder>(
      'starts wandering after initial cooldown',
      TestGameWithDreamfinder.new,
      (game) async {
        // Seed 242 walks out, then picks home and walks back before t=10s, so
        // an end-state check reads "never moved" — the observation must track
        // the whole run.
        final df = DreamfinderComponent(
          position: Vector2(256, 160),
          id: 'bot-dreamfinder',
          displayName: 'Dreamfinder',
          pathComponent: pathComponent,
          random: Random(242),
        );

        await game.world.add(pathComponent);
        await game.world.add(df);
        await game.ready();

        final initialPos = df.position.clone();

        var everWandered = false;
        for (var i = 0; i < 100; i++) {
          game.update(0.1);
          if (df.position != initialPos ||
              df.current?.name.startsWith('walk') == true) {
            everWandered = true;
          }
        }

        expect(everWandered, isTrue,
            reason: 'Dreamfinder should wander after cooldown');
      },
    );

    testWithGame<TestGameWithDreamfinder>(
      'returns to working state at wander destination',
      TestGameWithDreamfinder.new,
      (game) async {
        final df = DreamfinderComponent(
          position: Vector2(256, 160),
          id: 'bot-dreamfinder',
          displayName: 'Dreamfinder',
          pathComponent: pathComponent,
          random: Random(7),
        );

        await game.world.add(pathComponent);
        await game.world.add(df);
        await game.ready();
        final spawn = df.position.clone();

        // Working is also the spawn state, so the end state alone proves
        // nothing: record the states DF passes through instead.
        final states = _runRecording(game, df, ticks: 600);

        final firstWalk = states.indexWhere(_isWalk);
        expect(firstWalk, isNot(-1), reason: 'Dreamfinder never walked');
        expect(states.indexOf(DreamfinderState.working, firstWalk), isNot(-1),
            reason: 'Dreamfinder walked but never settled back to working');
        expect(df.position, isNot(spawn), reason: 'the walk moved him');
      },
    );

    testWithGame<TestGameWithDreamfinder>(
      'resumes wandering after greeting a player',
      TestGameWithDreamfinder.new,
      (game) async {
        final df = DreamfinderComponent(
          position: Vector2(256, 160),
          id: 'bot-dreamfinder',
          displayName: 'Dreamfinder',
          pathComponent: pathComponent,
          random: Random(7),
        );

        await game.world.add(pathComponent);
        await game.world.add(df);
        await game.ready();

        df.noticePlayer(Vector2(320, 160));

        final states = _runRecording(game, df, ticks: 200);

        final greeted = states.indexOf(DreamfinderState.surprised);
        expect(greeted, isNot(-1), reason: 'precondition: the greeting played');
        expect(states.indexWhere(_isWalk, greeted), isNot(-1),
            reason: 'Dreamfinder should walk again after greeting');
      },
    );

    testWithGame<TestGameWithDreamfinder>(
      'moveFromServer pauses autonomous wandering',
      TestGameWithDreamfinder.new,
      (game) async {
        final df = DreamfinderComponent(
          position: Vector2(256, 160),
          id: 'bot-dreamfinder',
          displayName: 'Dreamfinder',
          pathComponent: pathComponent,
        );

        await game.world.add(pathComponent);
        await game.world.add(df);
        await game.ready();

        df.moveFromServer([], [Vector2(320, 320)]);

        final posAfterServer = df.position.clone();
        for (var i = 0; i < 50; i++) {
          game.update(0.1);
        }

        expect(df.position, equals(posAfterServer));
      },
    );

    // -----------------------------------------------------------------------
    // Bounded wander (kDreamfinderWanderRadius) — the "small patrol" behaviour
    // -----------------------------------------------------------------------

    testWithGame<TestGameWithDreamfinder>(
      'wanderRadius 0 pins DF in place (standing host)',
      TestGameWithDreamfinder.new,
      (game) async {
        final df = DreamfinderComponent(
          position: Vector2(256, 160),
          id: 'bot-dreamfinder',
          displayName: 'Dreamfinder',
          pathComponent: pathComponent,
        );

        await game.world.add(pathComponent);
        await game.world.add(df);
        await game.ready();
        df.wanderRadius = 0; // stand still

        final initialPos = df.position.clone();
        for (var i = 0; i < 200; i++) {
          game.update(0.1);
        }

        expect(df.position, equals(initialPos),
            reason: 'wanderRadius 0 must never change position');
        expect(df.current, equals(DreamfinderState.working),
            reason: 'A pinned Dreamfinder stays in the working idle');
      },
    );

    testWithGame<TestGameWithDreamfinder>(
      'DF greets in place, does not walk over to the player',
      TestGameWithDreamfinder.new,
      (game) async {
        final df = DreamfinderComponent(
          position: Vector2(256, 160),
          id: 'bot-dreamfinder',
          displayName: 'Dreamfinder',
          pathComponent: pathComponent,
        );

        await game.world.add(pathComponent);
        await game.world.add(df);
        await game.ready();
        df.wanderRadius = 0; // isolate greeting from wander movement

        final initialPos = df.position.clone();

        // A player arrives far away — DF should glance (surprise) but not walk.
        df.noticePlayer(Vector2(800, 800));
        expect(df.current, equals(DreamfinderState.surprised));

        for (var i = 0; i < 200; i++) {
          game.update(0.1);
        }

        expect(df.position, equals(initialPos),
            reason: 'DF greets in place, never walks over to the player');
        expect(df.current, equals(DreamfinderState.working),
            reason: 'After the surprise glance, DF settles back to working');
      },
    );

    testWithGame<TestGameWithDreamfinder>(
      'bounded wander stays within radius of home',
      TestGameWithDreamfinder.new,
      (game) async {
        final df = DreamfinderComponent(
          position: Vector2(256, 160), // home cell (8, 5)
          id: 'bot-dreamfinder',
          displayName: 'Dreamfinder',
          pathComponent: pathComponent,
        );

        await game.world.add(pathComponent);
        await game.world.add(df);
        await game.ready();
        df.wanderRadius = 3;

        const homeX = 8, homeY = 5;
        var maxDeviation = 0;
        for (var i = 0; i < 600; i++) {
          game.update(0.1);
          final c = df.miniGridPosition;
          final dx = (c.x - homeX).abs();
          final dy = (c.y - homeY).abs();
          final dev = dx > dy ? dx : dy; // Chebyshev distance from home
          if (dev > maxDeviation) maxDeviation = dev;
        }

        // +1 tolerance for mid-transit interpolation rounding.
        expect(maxDeviation, lessThanOrEqualTo(df.wanderRadius + 1),
            reason: 'DF must stay within its small area (saw $maxDeviation)');
        expect(maxDeviation, greaterThan(0),
            reason: 'DF should actually wander off home within the area');
      },
    );

    test('fallback wander targets stay inside the territory rect', () {
      // Radius-3 square at (20,20) → cells 17..23 on both axes.
      final territory =
          const DreamfinderTerritory(center: Point(20, 20), radius: 3)
              .resolve(50);
      final df = DreamfinderComponent(
        position: Vector2(20 * 32, 20 * 32),
        id: 'bot-dreamfinder',
        displayName: 'Dreamfinder',
        pathComponent: pathComponent,
        territory: territory,
      );

      // Sample many picks — every one must land inside the square.
      for (var i = 0; i < 500; i++) {
        final (x, y) = df.debugPickWanderTarget();
        expect(territory.contains(x, y), isTrue,
            reason: 'picked ($x,$y) outside territory');
      }
    });
  });
}

bool _isWalk(DreamfinderState? s) => s?.name.startsWith('walk') ?? false;

/// Tick [game] in 0.1s steps, returning each state change [df] goes through.
List<DreamfinderState?> _runRecording(
  TestGameWithDreamfinder game,
  DreamfinderComponent df, {
  required int ticks,
}) {
  final states = <DreamfinderState?>[df.current];
  for (var i = 0; i < ticks; i++) {
    game.update(0.1);
    if (df.current != states.last) states.add(df.current);
  }
  return states;
}
