import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show FilteringTextInputFormatter;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/engine/engine.dart';
import '../../core/format.dart';
import '../../data/models.dart';
import '../../router.dart';
import '../../state/app_state.dart';
import '../../state/past_meals.dart';
import '../../services/api/meal_wire.dart' show maxPortionTenths, minPortionTenths, portionTenths;
import '../../services/health/health_source.dart' show newUuidV4;
import '../../services/share/meal_share.dart';
import '../widgets/common.dart';
import '../widgets/meal_share_card.dart';
import '../../state/session.dart';


/// P7 식사 확인·편집. 후보 칩(이름과 kcal이 함께 바뀜) · 먹은 양(0.1인분 단위) · 국물 −40% ·
/// 개수 스테퍼 · 먹은 것만 체크 · 실시간 합계. '확정'은 모의 상태를 갱신하고 P5가 엔진으로 다시 계산한다.
class MealEditScreen extends ConsumerStatefulWidget {
  const MealEditScreen({super.key, required this.slot, this.mealKey, this.searchOnly = false, this.date});
  final MealSlot slot;

  /// 연 끼니의 키(로컬 키 또는 서버 id). 없거나 못 찾으면 [slot] 에 새로 기록한다.
  final String? mealKey;
  final bool searchOnly;

  /// 지난 날(YYYY-MM-DD)의 끼니를 열 때 그 날짜. 끼니는 [pastMealsProvider] 에서 읽고,
  /// 확정·지우기는 서버 규칙([pastEditMode])대로만 연다. 건너뜀·공유는 오늘만. null 이면 오늘.
  final String? date;

  @override
  ConsumerState<MealEditScreen> createState() => _MealEditScreenState();
}

class _MealEditScreenState extends ConsumerState<MealEditScreen> {
  late List<MealItem> _items;
  late double _aiTotal;
  late MealRecord _origin;

  /// '몇 개입' 안내(D67)를 닫았거나 개입 수 창에서 저장·되돌린 항목 id. 이 화면에서만 기억한다.
  final _piecesPromptOff = <String>{};

  /// 이 화면이 다루는 끼니의 키(새 기록이면 확정할 때 이 키로 더해진다)
  late String _key;

  /// `meal=` 키로 열었는데 그 끼니가 목록에 없음 → 홈으로 돌아간다
  late bool _missing;

  /// 사진이 아직 서버에 올라가지 않은 촬영 끼니: 올라가고 분석이 끝날 때까지 확정하지 않는다(확정하면 끼니가 둘 생김)
  bool _uploadWaiting = false;

  /// 연 끼니를 찾아 화면 값을 채웠는지(지난 날은 그 날짜 끼니를 읽은 뒤에 채운다)
  bool _inited = false;

  /// AI 분석을 기다리는 중('지금 확정' 직후 · 분석 중 끼니를 연 경우). 초안이 오면 그 항목으로 바꾼다.
  late bool _waiting;

  /// 분석이 음식을 찾지 못함 → 검색으로 확정
  bool _searchFallback = false;

  /// 끼니 사진(이 폰의 공유용 7일 보관본, 없으면 서버 사본). 없으면 색 배경
  Uint8List? _photo;

  /// 사진 칸 비율([photoBoxAspect])
  double _photoAspect = 4 / 3;

  @override
  void initState() {
    super.initState();
    if (widget.date == null) {
      final key = widget.mealKey;
      _init(key == null ? null : ref.read(mealsProvider.notifier).byKey(key));
    }
  }

  /// 연 끼니로 화면 값을 채운다. 오늘은 initState 에서, 지난 날은 그 날짜 끼니를 읽은 첫 build 에서.
  /// [loadError] 가 있으면(그 날짜 끼니를 못 읽음) '기록을 찾지 못했어요' 대신 그 문구로 알린다.
  void _init(MealRecord? found, {String? loadError}) {
    _inited = true;
    final key = widget.mealKey;
    final past = widget.date != null;
    // 목록에 없는 끼니를 새로 기록하는 경우는 사진이 없다(카메라의 '사진 없이 기록'·빈 칸에서 검색)
    _origin = found ?? MealRecord(slot: widget.slot, localKey: 'local-${newUuidV4()}', photoless: true);
    _key = _origin.key;
    // 연 끼니가 없음(그새 지워짐 등): 예시 항목을 띄우지 않고 홈으로 돌아가 알린다. 키 없이 연 새 기록은 그대로.
    // 지난 날은 새로 기록하지 않으므로 키가 없어도 홈으로.
    _missing = (key != null || past) && found == null;
    if (_missing) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        showToast(context, loadError ?? '기록을 찾지 못했어요');
        context.go(R.home);
      });
    }
    // 지난 날은 분석을 기다리지 않는다: 항목이 없으면 검색으로
    final analyzing = !_missing && !widget.searchOnly && _origin.status == MealStatus.captured && !_origin.noAnalysis && !_origin.pendingUpload;
    _waiting = analyzing && !past;
    _uploadWaiting = !_missing && !past && !widget.searchOnly && _origin.pendingUpload && _origin.serverId == null && ref.read(apiProvider).isRemote;
    if (widget.searchOnly || _waiting || _missing || _uploadWaiting) {
      _items = const [];
      _aiTotal = 0;
    } else {
      // 항목이 없으면(업로드 대기·분석 불가·AI 끔·분석 없이 연 끼니·지난 날) 검색으로 확정한다
      _setDraft(_origin);
    }
    _loadPhoto();
  }

  /// 이 폰의 공유용 보관본, 없으면(사진이 있는 서버 끼니) 서버 사본(세션 메모리 캐시)
  Future<void> _loadPhoto() async {
    final bytes = await readMealPhoto(ref, _origin);
    if (mounted && bytes != null) {
      setState(() {
        _photo = bytes;
        _photoAspect = photoBoxAspect(bytes);
      });
    }
  }

  /// 끼니의 항목으로 화면을 채운다. 예시(프로토타입) 항목으로 채우지 않는다: 비어 있으면 '음식을 찾지 못했어요' 검색 화면.
  void _setDraft(MealRecord m) {
    _items = m.items;
    _aiTotal = m.aiKcal ?? _items.fold(0.0, (a, i) => a + i.rawKcal);
    if (_items.isEmpty) _searchFallback = true;
  }

  /// 기다리는 동안 끼니가 초안·분석 불가로 바뀌면 화면을 바꾼다
  void _onMealChanged(MealRecord next) {
    // 사진이 올라가면 분석 대기(또는 분석 없는 끼니면 검색)로 넘어간다
    if (_uploadWaiting && (!next.pendingUpload || next.serverId != null)) {
      setState(() {
        _uploadWaiting = false;
        _origin = next;
        _waiting = next.status == MealStatus.captured && !next.noAnalysis;
        if (!_waiting) _setDraft(next);
      });
      return;
    }
    if (!_waiting) return;
    if (next.status == MealStatus.draft) {
      setState(() {
        _waiting = false;
        _origin = next;
        _setDraft(next);
      });
    } else if (next.status == MealStatus.failed || next.noAnalysis) {
      setState(() {
        _waiting = false;
        _origin = next;
        _searchFallback = true;
      });
    }
  }

  @override
  void dispose() {
    super.dispose();
  }

  double get _total => _items.fold(0.0, (a, i) => a + i.kcal);

  void _update(int index, MealItem Function(MealItem) f) => setState(() => _items = [for (var i = 0; i < _items.length; i++) i == index ? f(_items[i]) : _items[i]]);

  void _addFood(String name, int kcal) {
    setState(() => _items = [
          ..._items,
          MealItem(id: 'u${_items.length}_$name', candidates: [name], candKcal: [kcal], portion: '1인분', kind: ItemKind.count, confidence: Confidence.manual),
        ]);
  }

  /// 음식 검색(식약처 DB) · 최근 음식 시트. 고른 음식은 1인분 kcal·food_code 로 항목에 들어간다(확정 시 input_type=search).
  Future<void> _openSearch({int? replaceIndex}) async {
    final picked = await showChSheet<Object>(context, builder: (_) => const _FoodSearchSheet());
    if (!mounted || picked == null) return;
    if (picked == _FoodSearchSheet.manual) {
      await _manualEntry();
      return;
    }
    final hit = picked as FoodHit;
    // 가공식품(상품, D63)은 1개 kcal 에 먹은 양 스테퍼(단위 라벨의 '개'·'회분'), 음식은 1인분 × 개수
    final unit = hit.unitLabel;
    MealItem item(String id) => MealItem(
          id: id,
          candidates: [hit.name],
          candKcal: [hit.kcal],
          foodCodes: [hit.foodCode],
          unitLabels: [unit],
          products: [hit.product],
          portion: '1인분', // 상품이면 카드가 unitLabels 의 라벨을 보인다
          kind: hit.product?.pieces != null ? ItemKind.count : (unit != null ? ItemKind.side : ItemKind.count), // 낱개 상품은 개수로
          confidence: Confidence.sure,
          fromSearch: true,
        );
    if (replaceIndex != null) {
      _update(replaceIndex, (it) => item(it.id));
    } else {
      setState(() => _items = [..._items, item('s${_items.length}_${hit.name}')]);
    }
  }

  /// 상품 항목의 '몇 개입'(D64): 개입 수를 저장하면 그 항목을 1개(약 7.5g) 단위로, 되돌리면 1회분 단위로. 먹은 양은 1부터 다시.
  /// AI 가 낱개 포장 하나로 본 항목(aiSinglePiece)이면 단위 정정이라 AI 대비 하향 수정이 아니므로(D67) 이 항목의 AI 초안 몫도
  /// 같은 단위(1단위 kcal × AI 양)로 다시 계산한다. 서버도 확정 때 같은 항목만 같은 식으로 맞춘다(rebase_ai_kcal_for_pieces).
  /// 그 밖의 항목은 사용자가 넣은 개입 수만으로 검토 기준을 낮추지 않는다(AI 초안 그대로).
  Future<void> _editPieces(int index) async {
    final it = _items[index];
    final p = it.product;
    final code = it.cand < it.foodCodes.length ? it.foodCodes[it.cand] : null;
    if (p == null || !p.canSplit || code == null) return;
    final picked = await showChDialog<Object>(
      context,
      title: '상자(포장)에 몇 개 들어 있나요?',
      body: _PiecesForm(initial: p.pieces),
      actions: const [],
    );
    if (picked == null || !mounted) return;
    final pieces = identical(picked, _PiecesForm.reset) ? null : picked as int;
    try {
      await ref.read(apiProvider).setProductPieces(code, pieces);
    } catch (e) {
      if (mounted) showToast(context, apiErrorText(e));
      return;
    }
    if (!mounted) return;
    setState(() {
      _piecesPromptOff.add(it.id);
      final cur = _items[index];
      var next = cur.withPieces(pieces);
      final unit = next.product?.unitKcal, oldAi = cur.aiKcal, units = cur.aiUnits;
      if (cur.aiSinglePiece && unit != null && oldAi != null && units != null && _aiTotal > 0) {
        final ai = round1(unit * units);
        _aiTotal = round1(_aiTotal - oldAi + ai);
        next = next.copyWith(aiKcal: ai);
      }
      _items = [for (var i = 0; i < _items.length; i++) i == index ? next : _items[i]];
    });
  }

  /// 직접 입력(이름·kcal). 입력 칸 컨트롤러는 창 안의 State 가 갖는다: 창이 닫히는 애니메이션 동안에도 칸이 다시 그려지므로
  /// 여기서 만들어 창이 닫히자마자 dispose 하면 'used after being disposed' 가 난다.
  Future<void> _manualEntry() async {
    final picked = await showChDialog<(String, int)>(context, title: '직접 입력', body: const _ManualEntryForm(), actions: const []);
    if (picked != null && mounted) _addFood(picked.$1, picked.$2);
  }

  Future<void> _confirm() async {
    final total = _total;
    if (total <= 0) return;
    final auto = _origin.status == MealStatus.auto;
    if (!widget.searchOnly && !auto && _aiTotal > 0 && total < 0.5 * _aiTotal) {
      final go = await showChDialog<bool>(
        context,
        title: 'AI 추정보다 50% 넘게 낮아요',
        body: Txt('AI 초안 약 ${fmtInt(_aiTotal)} kcal → 현재 약 ${fmtInt(total)} kcal(${fmtPct(total / _aiTotal)}). 그대로 확정할까요? 운영자가 확인할 수 있어요.'),
        actions: [
          Builder(builder: (ctx) => ChButton('다시 볼게요', kind: BtnKind.quiet, onPressed: () => Navigator.of(ctx).pop(false))),
          Builder(builder: (ctx) => ChButton('그대로 확정', onPressed: () => Navigator.of(ctx).pop(true))),
        ],
      );
      if (go != true) return;
    }
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    final key = _key;
    final aiKcal = _aiTotal > 0 ? _aiTotal : null;
    final MealSlot slot;
    final Future<String?> pending;
    final date = widget.date;
    if (date != null) {
      // 지난 날: 확정된 날짜면 정정으로
      final past = ref.read(pastMealsProvider(date).notifier);
      slot = past.byKey(key)?.slot ?? widget.slot;
      final finalDay = _pastMode() != PastEditMode.full;
      pending = past.confirm(key, _items, total, finalDay: finalDay, aiKcal: aiKcal);
    } else {
      final meals = ref.read(mealsProvider.notifier);
      slot = meals.byKey(key)?.slot ?? widget.slot; // 서버가 슬롯을 옮겼으면 그 슬롯
      pending = meals.confirm(slot, _items, total, key: key, aiKcal: aiKcal);
    }
    final snack = slot != MealSlot.snack && total < engine.rules.snackKcal;
    // 화면은 바로 홈으로(낙관적 반영), 서버 확정(meal-confirm / meal-manual)이 안 되면 되돌리고 알린다
    _goHome();
    if (snack) {
      messenger.showSnackBar(SnackBar(content: Text('${fmtInt(engine.rules.snackKcal)} kcal 미만은 간식으로 기록돼요 · 끼니 슬롯은 채우지 않아요')));
    }
    final err = await pending;
    if (err != null) {
      messenger.showSnackBar(SnackBar(content: Text(err)));
      return;
    }
    messenger.showSnackBar(SnackBar(
      content: Text('${slotLabel[slot]}을 확정했어요'),
      duration: const Duration(seconds: 6),
      persist: false,
      // 공유 카드는 오늘 끼니만(카드에 오늘 날짜가 찍힌다)
      action: date != null
          ? null
          : SnackBarAction(label: '공유', onPressed: () {
              final ctx = rootNavigatorKey.currentContext;
              if (ctx != null) showMealShareSheet(ctx, key);
            }),
    ));
  }

  /// 지난 날 끼니를 어디까지 고칠 수 있는지(장부를 아직 못 받았으면 null). 오늘이면 null.
  PastEditMode? _pastMode({bool watch = false}) {
    final date = widget.date;
    if (date == null) return null;
    final ledger = watch ? ref.watch(ledgerProvider).value : ref.read(ledgerProvider).value;
    return pastEditModeOn(ledger, date);
  }

  /// 홈으로. 지난 날 끼니였으면 홈도 그 날짜를 보여 준다(바뀐 목록이 바로 보이게).
  void _goHome() {
    final date = widget.date;
    final day = date == null ? null : dayOfLocalDate(curChallenge.start, date);
    if (day != null) ref.read(selectedDayProvider.notifier).set(day);
    context.go(R.home);
  }

  /// 이 끼니 지우기: 확인 창 → 서버 meal-delete → 홈으로 돌아가 안내. 서버가 거절하면 목록에 되돌리고 그 문구를 보여 준다.
  Future<void> _delete() async {
    final ok = await showChDialog<bool>(
      context,
      title: '이 기록을 지울까요?',
      body: const Txt('사진과 음식 기록이 지워지고 점수가 다시 계산돼요. 되돌릴 수 없어요.'),
      actions: [
        Builder(builder: (ctx) => ChButton('취소', kind: BtnKind.quiet, onPressed: () => Navigator.of(ctx).pop(false))),
        Builder(builder: (ctx) => ChButton('지우기', kind: BtnKind.critical, onPressed: () => Navigator.of(ctx).pop(true))),
      ],
    );
    if (ok != true || !mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    final date = widget.date;
    final pending = date == null ? ref.read(mealsProvider.notifier).delete(_key) : ref.read(pastMealsProvider(date).notifier).delete(_key);
    _goHome();
    final err = await pending;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(err ?? '기록을 지웠어요'), duration: const Duration(milliseconds: 2200)));
  }

  Future<void> _skip() async {
    final messenger = ScaffoldMessenger.of(context);
    final pending = ref.read(mealsProvider.notifier).skip(widget.slot);
    context.go(R.home);
    final err = await pending;
    if (err != null) messenger.showSnackBar(SnackBar(content: Text(err)));
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final slot = widget.slot;
    final label = slotLabel[slot]!;
    final date = widget.date;
    final isPast = date != null;
    final List<MealRecord> meals;
    if (date != null) {
      // 지난 날: 그 날짜 끼니를 읽은 뒤에 화면 값을 채운다(못 읽으면 없는 끼니로 보고 홈으로)
      final past = ref.watch(pastMealsProvider(date));
      if (!_inited) {
        if (past.hasValue) {
          final key = widget.mealKey;
          _init(key == null ? null : past.value!.where((m) => m.matches(key)).firstOrNull);
        } else if (past.hasError) {
          _init(null, loadError: apiErrorText(past.error!));
        } else {
          return ChScaffold(title: '$label 확인', backFallback: R.home, children: const [
            Padding(padding: EdgeInsets.symmetric(vertical: 24), child: Center(child: CircularProgressIndicator())),
          ]);
        }
      }
      meals = past.value ?? const [];
    } else {
      meals = ref.watch(mealsProvider);
      ref.listen<MealRecord?>(mealsProvider.select((l) => l.where((x) => x.matches(_key)).firstOrNull), (_, next) {
        if (next != null) _onMealChanged(next);
      });
    }
    // 지난 날 끼니를 고칠 수 있는지(오늘이면 null). 장부를 받기 전에는 버튼을 숨기고 기다린다.
    final pastMode = _pastMode(watch: true);
    final canEdit = !isPast || pastMode == PastEditMode.full || pastMode == PastEditMode.correctOnly;
    final readOnlyNote = pastMode == PastEditMode.readOnly;
    // 장부를 못 읽음: 고칠 수 있는지 몰라 버튼을 숨기고 새로고침을 안내한다
    final ledgerError = isPast && pastMode == null && ref.watch(ledgerProvider).hasError;
    // 지금 목록의 이 끼니(새 기록이면 아직 없음)
    final live = meals.where((x) => x.matches(_key)).firstOrNull;
    final skipsUsed = ref.watch(skipsUsedProvider);
    final skipsToday = meals.where((m) => m.status == MealStatus.skipped && m.slot != slot).length;
    final weekLeft = engine.rules.skipPerWeek - skipsUsed - skipsToday;
    final dayLeft = engine.rules.skipPerDay - skipsToday;
    // 오늘 더 쓸 수 있는 건너뜀: 하루 한도(D84)와 주 한도 중 먼저 걸리는 쪽
    final remaining = math.min(weekLeft, dayLeft);
    final skipLimit = remaining <= 0;
    final dayLimitHit = dayLeft <= 0 && weekLeft > 0;
    // 건너뜀은 끼니를 채운 기록이 없을 때만(비었거나 간식 수준 기록뿐인 슬롯)
    final canSkip = canSkipSlot(meals, slot, snackKcal: engine.rules.snackKcal);
    // 이미 섭취에 반영된 끼니(확정·자동 확정·정정)로 슬롯이 채워졌으면 건너뜀은 뜻이 없다: 버튼·한도 안내를 숨긴다.
    // 빈 칸·초안·간식 수준 기록은 지금처럼(꺼진 버튼과 안내 포함).
    final showSkip = !isPast && !(isCountedStatus((live ?? _origin).status) && !canSkip);
    final total = _total;
    final isSnackLevel = total > 0 && total < engine.rules.snackKcal;
    final auto = _origin.status == MealStatus.auto;
    final m = fmtM(meM);
    // 이 칸의 대체값(D61): 오늘은 오늘 엔진 결과 max(M_p, 전날 같은 끼니),
    // 지난 날은 그 날짜 장부 행에서 서버가 쓴 값(행이나 그 칸 값이 없으면 M_p)
    final sub = fmtM(isPast
        ? ref.watch(ledgerProvider).value?.where((r) => r.localDate == date).firstOrNull?.substituteValues[slot] ?? meM
        : ref.watch(todayResultProvider).intake.substituteFor(slot));
    // 간식은 대체값이 없어 1.3×AI 그대로 자동 확정(D55). 끼니는 max(M_p, 1.3×AI).
    final isSnackSlot = slot == MealSlot.snack;
    final autoVal = isSnackSlot ? engine.rules.autoConfirm * _aiTotal : engine.autoConfirmValue(curMe.bmr, _aiTotal);
    final k = '${fmtRatio(engine.rules.autoConfirm)}×AI';
    final autoRule = isSnackSlot ? k : 'max($m, $k)';
    final autoRuleAi = isSnackSlot ? '$k ${fmtInt(_aiTotal)}' : 'max($m, $k ${fmtInt(_aiTotal)})';
    final finalizeAt = currentSession.finalizeTime;
    final editHours = currentEditWindow.inHours;
    final sure = _items.where((i) => i.confidence == Confidence.sure).length;
    final check = _items.where((i) => i.confidence == Confidence.check).length;
    final unchecked = _items.where((i) => !i.checked).length;
    final searchMode = (widget.searchOnly || _searchFallback) && _items.isEmpty;
    // '몇 개입' 안내는 확정 전 끼니에서만(확정하면 낱개 표시는 남지 않는다)
    final piecesPrompts = canEdit && _origin.status != MealStatus.confirmed && _origin.status != MealStatus.corrected;

    // 사진이 있으면 잘리지 않게 제 비율(세로 4:5 ~ 가로 16:9)로, 없으면 150 높이 띠
    Widget photoBox() => Container(
          height: _photo == null ? 150 : null,
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
          alignment: Alignment.bottomLeft,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            image: _photo == null ? null : DecorationImage(image: MemoryImage(_photo!), fit: BoxFit.cover),
            gradient: _photo != null
                ? null
                : const LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [Color(0xFFB3552D), Color(0xFF7A3417), Color(0xFF3B1A0D)]),
          ),
          child: Semantics(
            label: '$label 사진',
            // 좁은 폭에서는 태그 글자를 줄여 넘치지 않게
            child: Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
              Flexible(child: _Tag('$label${_origin.time.isEmpty ? '' : ' · ${_origin.time}'}')),
              const SizedBox(width: 8),
              // 연결이 끊겨 늦게 올라간 사진(서버 late_upload): 촬영 시각 기준으로 계산됐음을 알린다(06 지연 업로드 배지)
              Flexible(
                  child: (live ?? _origin).lateUpload
                      ? const _Tag('지연 업로드 · 촬영 시각 기준', icon: Icons.cloud_upload_rounded)
                      : const _Tag('인앱 촬영 · 서버 시각', icon: Icons.photo_camera_rounded)),
            ]),
          ),
        );
    // 사진이 있으면 잘리지 않게 제 비율(세로 4:5 ~ 가로 16:9)로, 없으면 150 높이 띠
    Widget photo() => _photo == null ? photoBox() : AspectRatio(aspectRatio: _photoAspect, child: photoBox());
    // 사진 없는 기록(사진 없이 기록·검색·직접 입력): 사진 자리와 촬영 표시를 그리지 않는다
    final noPhoto = _origin.photoless && _photo == null;

    // 없는 끼니: 첫 프레임 뒤 홈으로 돌아가므로 빈 화면만(확정 버튼 없음)
    if (_missing) return ChScaffold(title: '$label 확인', backFallback: R.home, children: const []);

    if (_uploadWaiting) {
      return ChScaffold(
        title: '$label 확인',
        backFallback: R.home,
        gap: 10,
        children: [
          photo(),
          InfoBanner(
            tone: Tone.warn,
            icon: Icons.cloud_upload_rounded,
            child: boldThen(context, '사진을 아직 올리지 못했어요.', ' 연결되면 자동으로 올리고, 분석이 끝나면 여기서 확정할 수 있어요.', color: c.warn),
          ),
          ChButton('홈에서 기다리기', kind: BtnKind.secondary, onPressed: () => context.go(R.home)),
          const InlineNote(Icons.info_rounded, '사진은 이 폰에 저장돼 있어요. 앱을 닫아도 다음에 열 때 이어서 올려요.'),
        ],
      );
    }

    if (_waiting) {
      return ChScaffold(
        title: '$label 확인',
        backFallback: R.home,
        gap: 10,
        children: [
          photo(),
          InfoBanner(
            tone: Tone.brand,
            icon: Icons.hourglass_top_rounded,
            child: boldThen(context, 'AI가 음식을 보고 있어요.', ' 보통 몇 초 걸려요. 끝나면 항목이 여기에 나와요.'),
          ),
          const Padding(padding: EdgeInsets.symmetric(vertical: 12), child: Center(child: CircularProgressIndicator())),
          ChButton('검색으로 기록', kind: BtnKind.secondary, icon: Icons.search_rounded, onPressed: () => setState(() {
                _waiting = false;
                _searchFallback = true;
              })),
          ChButton('홈에서 기다리기', kind: BtnKind.quiet, onPressed: () => context.go(R.home)),
          const InlineNote(Icons.notifications_rounded, '홈으로 가도 분석은 계속돼요. 끝나면 알려드려요.'),
        ],
      );
    }

    final children = <Widget>[
      if (!noPhoto) photo(),
      if (readOnlyNote) InlineNote(Icons.lock_rounded, '수정 기한(확정 후 ${currentEditWindow.inHours}시간)이 지나 볼 수만 있어요'),
      if (ledgerError) const InlineNote(Icons.info_rounded, '점수 정보를 불러오지 못했어요. 당겨서 새로고침해 주세요'),
      if (searchMode && readOnlyNote)
        const InlineNote(Icons.info_rounded, '확정된 음식 항목이 없어요')
      else if (searchMode && canEdit) ...[
        if (noPhoto)
          InfoBanner(
            tone: Tone.brand,
            icon: Icons.search_rounded,
            child: boldThen(context, '사진 없이 기록해요.', ' 음식 이름으로 검색하거나 직접 입력해 주세요. 확정하기 전까지는 $sub kcal로 잠정 계산돼요.', color: c.brand),
          )
        else
          InfoBanner(
            tone: Tone.warn,
            icon: Icons.search_rounded,
            child: boldThen(context, '음식을 찾지 못했어요.', ' 이름으로 검색해 주세요. 사진은 저장됐고, 확정하기 전까지는 $sub kcal로 잠정 계산돼요.', color: c.warn),
          ),
        ChButton('음식 이름 검색 · 최근 음식', kind: BtnKind.secondary, icon: Icons.search_rounded, onPressed: _openSearch),
        ChButton('직접 입력 (이름·kcal)', kind: BtnKind.quiet, icon: Icons.edit_rounded, onPressed: _manualEntry),
      ] else ...[
        ChCard(
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Row(crossAxisAlignment: CrossAxisAlignment.baseline, textBaseline: TextBaseline.alphabetic, children: [
              const Txt.cap('현재'),
              const Spacer(),
              Semantics(
                liveRegion: true,
                label: '현재 약 ${fmtInt(total)} kcal',
                child: ExcludeSemantics(
                  child: TweenAnimationBuilder<double>(
                    tween: Tween(end: total),
                    duration: reduceMotion(context) ? Duration.zero : const Duration(milliseconds: 200),
                    builder: (_, v, _) => Row(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.baseline, textBaseline: TextBaseline.alphabetic, children: [
                      Txt('약 ', size: 15, color: c.fg2),
                      NumText(fmtInt(v), size: 27, weight: FontWeight.w700, unit: 'kcal'),
                    ]),
                  ),
                ),
              ),
            ]),
            Align(
              alignment: Alignment.centerRight,
              // 0개인 부분은 빼고 보인다
              child: Txt.cap([
                'AI 초안 약 ${fmtInt(_aiTotal)}',
                if (sure > 0) '$sure개 확실',
                if (check > 0) '$check개 확인 필요',
                if (unchecked > 0) '$unchecked개 먹지 않음',
              ].join(' · ')),
            ),
          ]),
        ),
        if (auto)
          InfoBanner(
            tone: Tone.warn,
            icon: Icons.schedule_rounded,
            child: boldThen(context, '자동 확정 ${fmtInt(autoVal)} kcal', ' · $finalizeAt까지 확정하지 않아 $autoRuleAi으로 계산됐어요.${readOnlyNote ? '' : ' 아래 항목을 고쳐 저장하면 확정값으로 바뀌어요($editHours시간 안).'}', color: c.warn),
          ),
        if (isSnackLevel)
          InfoBanner(
            tone: Tone.neutral,
            icon: Icons.cookie_rounded,
            child: boldThen(context, '${fmtInt(engine.rules.snackKcal)} kcal 미만은 간식이에요.', ' 섭취에는 더해지지만 끼니 슬롯은 채우지 않아요.${!isPast && canSkip && !skipLimit ? ' 이 끼니를 먹지 않았다면 건너뜀을 눌러 주세요.' : ''}', color: c.fg2),
          ),
        for (var i = 0; i < _items.length; i++)
          // 보기만 하는 지난 날 끼니는 항목을 바꿀 수 없다
          IgnorePointer(
            ignoring: !canEdit,
            child: _ItemCard(item: _items[i], readOnly: !canEdit, onChange: (f) => _update(i, f), onSearch: () => _openSearch(replaceIndex: i), onRemove: () => setState(() => _items = [..._items]..removeAt(i)),
                onPieces: () => _editPieces(i),
                prompt: piecesPrompts && !_piecesPromptOff.contains(_items[i].id) ? _items[i].piecesPrompt : PiecesPrompt.none,
                onDismissPrompt: () => setState(() => _piecesPromptOff.add(_items[i].id))),
          ),
        if (canEdit) ...[
          ChButton('항목 추가 — 검색 · 최근 음식 · 직접 입력', kind: BtnKind.secondary, icon: Icons.add_rounded, onPressed: _openSearch),
          const InlineNote(Icons.check_box_rounded, '먹은 것만 체크해 두세요. 체크를 풀면 그 항목은 계산에서 빠져요. 이름을 바꾸면 kcal도 함께 바뀌어요.'),
        ],
        if (!isPast || pastMode == PastEditMode.full)
          InlineNote(Icons.schedule_rounded, '$finalizeAt까지 확정하지 않으면 $autoRule kcal로 자동 확정돼요. 그 뒤 $editHours시간 안에는 고칠 수 있어요.'),
        const Disclaimer('모든 kcal은 추정이에요 · 확정값만 순위에 반영돼요'),
      ],
    ];
    // 지우기는 서버에 있는 끼니만, 지난 날은 확정 전 날짜만(확정된 날짜는 서버가 거절)
    final canDelete = live?.serverId != null && (!isPast || pastMode == PastEditMode.full);

    return ChScaffold(
      title: slot == MealSlot.snack ? '간식 확인' : '$label 확인',
      backFallback: R.home,
      // 지난 날: 당겨서 장부(고칠 수 있는지)와 그 날짜 끼니를 다시 읽는다
      onRefresh: date == null
          ? null
          : () async {
              ref.invalidate(ledgerProvider);
              ref.invalidate(pastMealsProvider(date));
              await ref.read(ledgerProvider.future).then((_) {}, onError: (_) {});
            },
      actions: [
        // 공유 카드는 오늘 끼니만(카드에 오늘 날짜가 찍힌다)
        if (!isPast && live != null && canShareMeal(live))
          IconButton(onPressed: () => showMealShareSheet(context, _key), tooltip: '공유', icon: Icon(Icons.ios_share_rounded, color: c.fg), constraints: const BoxConstraints(minWidth: 48, minHeight: 48)),
        // 서버에 있는 끼니만 지울 수 있다(사진·항목을 서버가 지우고 점수를 다시 계산)
        if (canDelete)
          IconButton(onPressed: _delete, tooltip: '기록 지우기', icon: Icon(Icons.delete_rounded, color: c.fg), constraints: const BoxConstraints(minWidth: 48, minHeight: 48)),
      ],
      gap: 10,
      cta: !canEdit
          ? null
          : Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              // 체크를 모두 풀면 확정할 수 없다(0 kcal 확정 방지) — 왜 버튼이 꺼졌는지 알린다
              if (!searchMode && _items.isNotEmpty && total <= 0)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Row(children: [
                    Icon(Icons.info_rounded, size: 14, color: c.warn),
                    const SizedBox(width: 4),
                    Expanded(child: Txt.cap('체크한 음식이 없어요. 먹은 것을 체크해 주세요.${canDelete ? ' 먹지 않았다면 위의 휴지통으로 기록을 지워 주세요.' : ''}', color: c.warn)),
                  ]),
                ),
              // 건너뜀은 오늘만, 이미 반영된 끼니에는 없다
              if (showSkip && skipLimit && !searchMode)
                Padding(padding: const EdgeInsets.only(bottom: 8), child: Row(children: [Icon(Icons.info_rounded, size: 14, color: c.warn), const SizedBox(width: 4), Expanded(child: Txt.cap('${dayLimitHit ? '오늘 건너뜀 ${engine.rules.skipPerDay}회' : '이번 주 건너뜀 ${engine.rules.skipPerWeek}회'}를 모두 썼어요. 안 먹은 끼니는 $sub kcal로 계산돼요.', color: c.warn))])),
              Row(children: [
                if (showSkip) ...[
                  ChButton(skipLimit ? '건너뜀' : '건너뜀 (남은 $remaining회)', kind: BtnKind.quiet, expand: false, onPressed: skipLimit || !canSkip ? null : _skip),
                  const SizedBox(width: 8),
                ],
                Expanded(
                  child: ChButton(
                    // 자동 확정·확정된 날짜의 끼니는 고쳐 저장(정정)
                    '${auto || pastMode == PastEditMode.correctOnly ? '수정 저장' : '확정'}${searchMode ? '' : ' · 약 ${fmtInt(total)} kcal'}',
                    icon: Icons.check_rounded,
                    onPressed: total > 0 ? _confirm : null,
                  ),
                ),
              ]),
            ]),
      children: children,
    );
  }
}

/// '몇 개입' 입력(2~200). 저장하면 개수, '1회분 기준으로 되돌리기'면 [reset], 취소면 null 로 창을 닫는다.
/// '직접 입력' 창 본문. 올바른 이름·kcal 이면 (이름, kcal) 로, 아니면(취소·빈 값) null 로 닫는다.
class _ManualEntryForm extends StatefulWidget {
  const _ManualEntryForm();

  @override
  State<_ManualEntryForm> createState() => _ManualEntryFormState();
}

class _ManualEntryFormState extends State<_ManualEntryForm> {
  final _name = TextEditingController();
  final _kcal = TextEditingController();

  @override
  void dispose() {
    _name.dispose();
    _kcal.dispose();
    super.dispose();
  }

  void _add() {
    final name = _name.text.trim(), k = int.tryParse(_kcal.text);
    Navigator.of(context).pop(name.isNotEmpty && k != null && k > 0 ? (name, k) : null);
  }

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        ...spaced([
          ChInput(controller: _name, numeric: false, label: '음식 이름', hint: '예: 엄마표 김밥'),
          ChInput(controller: _kcal, label: 'kcal (추정)', unit: 'kcal', hint: '350', maxLength: 5),
        ], gap: 10),
        const SizedBox(height: 16),
        Row(children: [
          Expanded(child: ChButton('취소', kind: BtnKind.quiet, onPressed: () => Navigator.of(context).pop())),
          const SizedBox(width: 8),
          Expanded(child: ChButton('추가', onPressed: _add)),
        ]),
      ]);
}

class _PiecesForm extends StatefulWidget {
  const _PiecesForm({this.initial});

  /// 지금 쓰는 개입 수(낱개로 계산 중일 때만). 있으면 되돌리기를 보인다
  final int? initial;

  static const reset = Object();

  @override
  State<_PiecesForm> createState() => _PiecesFormState();
}

class _PiecesFormState extends State<_PiecesForm> {
  late final _text = TextEditingController(text: widget.initial?.toString() ?? '');
  String? _error;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _save() {
    final n = int.tryParse(_text.text.trim());
    if (n == null || n < minPieces || n > maxPieces) {
      setState(() => _error = '$minPieces~$maxPieces 사이 숫자를 넣어 주세요');
      return;
    }
    Navigator.of(context).pop(n);
  }

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        ChInput(controller: _text, hint: '예: 24', unit: '개', maxLength: 3, inputFormatters: [FilteringTextInputFormatter.digitsOnly]),
        const SizedBox(height: 8),
        const Txt.cap('포장에 적힌 ○개입 숫자를 넣어 주세요'),
        if (_error != null) Padding(padding: const EdgeInsets.only(top: 6), child: Txt.cap(_error!, color: context.c.critical)),
        if (widget.initial != null)
          Align(alignment: Alignment.centerLeft, child: ChLink('1회분 기준으로 되돌리기', trailing: false, onTap: () => Navigator.of(context).pop(_PiecesForm.reset))),
        const SizedBox(height: 12),
        Row(children: [
          Expanded(child: ChButton('취소', kind: BtnKind.quiet, onPressed: () => Navigator.of(context).pop())),
          const SizedBox(width: 8),
          Expanded(child: ChButton('저장', onPressed: _save)),
        ]),
      ]);
}

class _Tag extends StatelessWidget {
  const _Tag(this.text, {this.icon});
  final String text;
  final IconData? icon;
  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
        decoration: BoxDecoration(color: const Color(0x73000000), borderRadius: BorderRadius.circular(999)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          if (icon != null) ...[Icon(icon, size: 14, color: Colors.white), const SizedBox(width: 4)],
          Flexible(child: Txt(text, size: 11, weight: FontWeight.w600, color: Colors.white, maxLines: 1)),
        ]),
      );
}

/// 이 kcal 을 넘는 항목은 카드에 양 확인 한 줄을 띄운다(D73, 확정은 막지 않음)
const bigItemKcal = 1500;

class _ItemCard extends StatelessWidget {
  const _ItemCard({required this.item, required this.onChange, required this.onSearch, required this.onRemove, required this.onPieces,
      this.prompt = PiecesPrompt.none, this.onDismissPrompt, this.readOnly = false});
  final MealItem item;

  /// 보기만 하는 끼니(수정 기한이 지난 지난 날): 체크는 꺼진 모양, 후보 칩·검색·먹은 양 스테퍼·국물·개수는 그리지 않는다.
  /// 먹은 양은 '가정 분량' 한 줄로 보인다.
  final bool readOnly;

  /// 상품 항목의 '낱개로 계산'(몇 개입) 창을 연다
  final VoidCallback onPieces;

  /// '몇 개입' 안내(D67): 낱개 포장 한 개로 보이면 배너, 1회분 단위면 조용한 한 줄. 배너는 닫을 수 있다.
  final PiecesPrompt prompt;
  final VoidCallback? onDismissPrompt;
  final void Function(MealItem Function(MealItem)) onChange;
  final VoidCallback onSearch;
  final VoidCallback onRemove;

  /// 지금 고른 먹은 양 기준 분량(밥은 공기, 상품은 단위 라벨, 개수 항목은 개수). 스테퍼를 바꾸면 함께 바뀐다.
  /// 무게를 모르거나 0 이면 g 은 쓰지 않는다.
  String _assume() {
    final it = item;
    final tenths = portionTenths(it.mult);
    final amt = tenths % 10 == 0 ? '${tenths ~/ 10}' : (tenths / 10).toStringAsFixed(1);
    final broth = it.brothOff ? ' · 국물 안 먹음 −40%' : '';
    String grams(num? g) => g == null || g <= 0 || fmtInt(g) == '0' ? '' : ' · 약 ${fmtInt(g)} g';
    final unit = it.unitLabel;
    if (unit != null) {
      return switch (it.kind) {
        ItemKind.count => '$unit × ${it.count}',
        _ => '$unit${tenths == 10 ? '' : ' × $amt'}${it.kind == ItemKind.soup ? broth : ''}',
      };
    }
    final g = it.grams == null ? null : it.grams! * it.mult;
    switch (it.kind) {
      case ItemKind.rice:
        return '$amt공기${grams(g)}';
      case ItemKind.count:
        final unit = it.portion == '조각' ? '조각' : it.portion.replaceFirst(RegExp('^1'), '');
        return '${it.count}$unit${grams(g == null ? null : g * it.count)}';
      case ItemKind.soup:
        return '$amt인분${grams(g)}$broth';
      case ItemKind.side:
        final base = it.portion == '1인분' ? '$amt인분' : '${it.portion}${tenths == 10 ? '' : ' × $amt'}';
        return '$base${grams(g)}';
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final it = item;
    final off = !it.checked;
    final conf = switch (it.confidence) {
      Confidence.sure => const ChChip('확실', tone: Tone.good, icon: Icons.check_rounded),
      Confidence.check => const ChChip('확인 필요', tone: Tone.warn, icon: Icons.priority_high_rounded),
      Confidence.manual => const ChChip('직접 입력', icon: Icons.edit_rounded),
    };
    Widget stepper(String dec, String inc, String value, VoidCallback? onDec, VoidCallback? onInc) => Container(
          decoration: BoxDecoration(border: Border.all(color: c.borderStrong), borderRadius: BorderRadius.circular(999)),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            IconButton(onPressed: onDec, tooltip: dec, icon: const Icon(Icons.remove_rounded, size: 18), constraints: const BoxConstraints(minWidth: 44, minHeight: 40), padding: EdgeInsets.zero),
            SizedBox(width: 32, child: Center(child: Semantics(liveRegion: true, child: NumText(value, size: 16, weight: FontWeight.w700)))),
            IconButton(onPressed: onInc, tooltip: inc, icon: const Icon(Icons.add_rounded, size: 18), constraints: const BoxConstraints(minWidth: 44, minHeight: 40), padding: EdgeInsets.zero),
          ]),
        );
    Widget row(String text, Widget trailing) => Row(children: [Expanded(child: Txt.cap(text, color: c.fg2)), trailing]);

    // 후보 칩 kcal: 개수 항목은 이 카드와 같게 개수 × 1개 크기까지 곱한다
    final candMult = it.kind == ItemKind.count ? it.count * it.mult : 1.0;
    return ChCard(
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: spaced([
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Opacity(
            opacity: readOnly ? 0.45 : 1,
            child: ChCheck(value: it.checked, onChanged: readOnly ? null : (v) => onChange((i) => i.copyWith(checked: v)), label: '${it.name} 먹었어요'),
          ),
          const SizedBox(width: 2),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Wrap(spacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  Txt(it.name, size: 16, weight: FontWeight.w700, color: off ? c.fg2 : c.fg, strike: off),
                  conf,
                ]),
                Txt.cap('가정 분량 · ${_assume()}'),
              ]),
            ),
          ),
          Padding(padding: const EdgeInsets.only(top: 10), child: NumText(fmtInt(it.rawKcal), size: 21, weight: FontWeight.w700, color: off ? c.fg2 : c.fg, unit: 'kcal')),
        ]),
        // 1,500 kcal 넘는 항목: 확정은 막지 않고 양만 한 번 더 보게 한다(D73). 고칠 수 없는 끼니에는 묻지 않는다.
        if (!readOnly && !off && it.rawKcal > bigItemKcal)
          Row(children: [
            Icon(Icons.info_rounded, size: 14, color: c.warn),
            const SizedBox(width: 4),
            Expanded(child: Txt.cap('한 항목이 1,500 kcal 넘어요 · 양을 확인해 주세요', color: c.warn)),
          ]),
        // 서버가 조각 수를 그릇 수로 낸 것으로 보고 양을 인분으로 바꾼 항목(초밥 12점 → 1.2인분, D73)
        if (!readOnly && it.aiPieceGuard && !off)
          InfoBanner(
            tone: Tone.warn,
            icon: Icons.restaurant_rounded,
            child: boldThen(context, '조각 수로 보여 양을 인분으로 바꿨어요.', ' 실제로 먹은 양이 맞는지 확인해 주세요.', color: c.warn),
          ),
        // AI 가 낱개 포장 하나로 본 상품: 1회분으로 잡혀 크게 잡히지 않게 몇 개입인지 먼저 묻는다(D67)
        if (!readOnly && prompt == PiecesPrompt.banner && !off)
          InfoBanner(
            tone: Tone.brand,
            icon: Icons.inventory_2_rounded,
            onClose: onDismissPrompt,
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              boldThen(context, '낱개 포장 한 개로 보여요.', ' 상자에 몇 개 들어 있는지 넣으면 한 개 기준으로 계산해요.'),
              const SizedBox(height: 8),
              ChButton('몇 개입인지 넣기', small: true, expand: false, onPressed: onPieces),
            ]),
          ),
        // 편집 도구(후보 칩·검색·먹은 양·국물·개수): 보기만 하는 끼니에는 없다
        if (!readOnly)
        Opacity(
          opacity: off ? 0.5 : 1,
          child: IgnorePointer(
            ignoring: off,
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: spaced([
              Semantics(
                container: true,
                label: '음식 후보',
                child: Wrap(spacing: 6, runSpacing: 6, children: [
                  for (var ci = 0; ci < it.candidates.length; ci++)
                    Semantics(
                      inMutuallyExclusiveGroup: true,
                      checked: ci == it.cand,
                      button: true,
                      label: '${it.candidates[ci]} ${fmtInt(it.candKcal[ci] * candMult)} kcal',
                      excludeSemantics: true,
                      child: InkWell(
                        borderRadius: BorderRadius.circular(999),
                        onTap: () => onChange((i) => i.copyWith(cand: ci)),
                        child: Container(
                          constraints: const BoxConstraints(minHeight: 36),
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          decoration: BoxDecoration(
                            color: ci == it.cand ? c.brandSoft : c.bg,
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(color: ci == it.cand ? c.brand : c.border, width: ci == it.cand ? 2 : 1),
                          ),
                          child: Row(mainAxisSize: MainAxisSize.min, children: [
                            Txt(it.candidates[ci], size: 12, weight: ci == it.cand ? FontWeight.w600 : FontWeight.w400, color: ci == it.cand ? c.brand : c.fg),
                            const SizedBox(width: 4),
                            NumText(fmtInt(it.candKcal[ci] * candMult), size: 13, color: c.fg2),
                          ]),
                        ),
                      ),
                    ),
                  InkWell(
                    borderRadius: BorderRadius.circular(999),
                    onTap: onSearch,
                    child: Container(
                      constraints: const BoxConstraints(minHeight: 36),
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      decoration: BoxDecoration(color: c.bg, borderRadius: BorderRadius.circular(999), border: Border.all(color: c.border)),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [Icon(Icons.search_rounded, size: 14, color: c.fg), const SizedBox(width: 2), const Txt('검색', size: 12)]),
                    ),
                  ),
                ]),
              ),
              if (it.kind != ItemKind.count) _PortionStepper(item: it, onChange: onChange),
              // 포장 크기를 아는 상품만: '몇 개입'으로 1개 단위 계산(D64)
              if (it.product case final p? when p.canSplit)
                Row(children: [
                  // 1회분 단위이고 개입 수를 넣은 적이 없으면 같은 줄에 조용한 안내(D67)
                  Expanded(child: prompt == PiecesPrompt.hint ? Txt.cap('낱개 포장이면 몇 개입인지 넣어 주세요', color: c.fg2) : const SizedBox.shrink()),
                  ChLink(p.pieces == null ? '낱개로 계산' : '낱개 ${p.pieces}개 기준 · 바꾸기', trailing: false, onTap: onPieces),
                ]),
              if (it.kind == ItemKind.soup)
                row('국물 안 먹음 (−40%)', ChSwitch(value: it.brothOff, onChanged: (v) => onChange((i) => i.copyWith(brothOff: v)), label: '국물 안 먹음')),
              if (it.kind == ItemKind.count)
                row('개수', stepper('하나 빼기', '하나 더하기', '${it.count}', it.count > 1 ? () => onChange((i) => i.copyWith(count: i.count - 1)) : null, it.count < 9 ? () => onChange((i) => i.copyWith(count: i.count + 1)) : null)),
              // 개수 항목: 개수 아래 1개 크기 배수(AI 가 예측한 크기를 지킨다)
              if (it.kind == ItemKind.count) _PortionStepper(item: it, onChange: onChange),
              if (it.confidence == Confidence.manual)
                Align(alignment: Alignment.centerRight, child: ChLink('항목 삭제', trailing: false, onTap: onRemove)),
            ], gap: 10)),
          ),
        ),
      ], gap: 10)),
    );
  }
}

/// 먹은 양(밥·국·반찬·기타 공통, D60): 0.1인분 단위 스테퍼(0.1~3.0) + ½·1·1.5·2 빠른 선택.
/// 개수 항목은 같은 스테퍼로 '1개 크기'(0.1배 단위)를 고른다. 가공식품(상품)은 단위 라벨의 '개'·'회분' 단위(D63).
/// 값은 0.1 단위 정수로 더하고 빼서 배수 = 정수 / 10 (부동소수 오차가 쌓이지 않게).
class _PortionStepper extends StatelessWidget {
  const _PortionStepper({required this.item, required this.onChange});
  final MealItem item;
  final void Function(MealItem Function(MealItem)) onChange;

  static const _quick = [(5, '½'), (10, '1'), (15, '1.5'), (20, '2')];

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final tenths = portionTenths(item.mult);
    final isCount = item.kind == ItemKind.count;
    final product = item.unitLabel;
    final unit = isCount ? '배' : (product != null ? productStepUnit(product) : (item.kind == ItemKind.rice ? '공기' : '인분'));
    final label = isCount ? '1개 크기' : '먹은 양';
    final text = '${(tenths / 10).toStringAsFixed(1)}$unit';
    void set(int t) => onChange((i) => i.copyWith(mult: t.clamp(minPortionTenths, maxPortionTenths) / 10));
    Widget btn(String tip, IconData icon, VoidCallback? onTap) => IconButton(
          onPressed: onTap,
          tooltip: tip,
          icon: Icon(icon, size: 20),
          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
          padding: EdgeInsets.zero,
        );
    // 이름 줄은 스테퍼 위에 따로 둔다(좁은 폭에서 스테퍼 테두리와 겹치지 않게)
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Txt.cap(isCount ? label : '$label · 0.1$unit 단위', color: c.fg2),
      const SizedBox(height: 6),
      Center(
        child: Container(
          decoration: BoxDecoration(border: Border.all(color: c.borderStrong), borderRadius: BorderRadius.circular(999)),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            btn(isCount ? '1개 크기 줄이기' : '덜 먹음', Icons.remove_rounded, tenths > minPortionTenths ? () => set(tenths - 1) : null),
            SizedBox(
              width: 68,
              child: Center(child: Semantics(liveRegion: true, label: '$label $text', excludeSemantics: true, child: Txt(text, size: 16, weight: FontWeight.w700))),
            ),
            btn(isCount ? '1개 크기 늘리기' : '더 먹음', Icons.add_rounded, tenths < maxPortionTenths ? () => set(tenths + 1) : null),
          ]),
        ),
      ),
      const SizedBox(height: 8),
      ChSeg<int>(small: true, label: '$label 빠른 선택', items: _quick, value: tenths, onChanged: set),
    ]);
  }
}

/// 검색 시트: 입력이 비면 최근 음식, 입력하면 250 ms 뒤 서버 검색(food_search).
class _FoodSearchSheet extends ConsumerStatefulWidget {
  const _FoodSearchSheet();

  /// "직접 입력" 선택 표시
  static const manual = Object();

  @override
  ConsumerState<_FoodSearchSheet> createState() => _FoodSearchSheetState();
}

class _FoodSearchSheetState extends ConsumerState<_FoodSearchSheet> {
  final _q = TextEditingController();
  Timer? _debounce;
  List<FoodHit> _hits = const [];
  bool _loading = true;
  String? _error;
  int _seq = 0;

  @override
  void initState() {
    super.initState();
    _load('');
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _q.dispose();
    super.dispose();
  }

  void _onChanged(String v) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 250), () => _load(v.trim()));
    setState(() {});
  }

  Future<void> _load(String q) async {
    final seq = ++_seq; // 늦게 온 이전 응답은 버린다
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final api = ref.read(apiProvider);
      final hits = q.isEmpty ? await api.recentFoods() : await api.searchFoods(q);
      if (!mounted || seq != _seq) return;
      setState(() {
        _hits = hits;
        _loading = false;
      });
    } catch (e) {
      if (!mounted || seq != _seq) return;
      setState(() {
        _hits = const [];
        _loading = false;
        _error = apiErrorText(e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final q = _q.text.trim();
    final label = _loading
        ? (q.isEmpty ? '최근 음식을 불러오고 있어요' : '검색하고 있어요')
        : _error ?? (q.isEmpty ? (_hits.isEmpty ? '최근 30일 동안 확정한 음식이 없어요' : '최근 음식') : (_hits.isEmpty ? '찾는 음식이 없어요 · 직접 입력해 주세요' : '검색 결과 ${_hits.length}건'));
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: spaced([
      const Txt.title('음식 검색'),
      ChInput(controller: _q, numeric: false, hint: '음식 이름 검색 (식약처 DB)', leading: Icon(Icons.search_rounded, size: 20, color: c.fg2), onChanged: _onChanged),
      Semantics(liveRegion: true, child: Txt.cap(label, weight: FontWeight.w600, color: _error != null ? c.critical : null)),
      Wrap(spacing: 6, runSpacing: 6, children: [
        for (final h in _hits)
          InkWell(
            borderRadius: BorderRadius.circular(999),
            onTap: () => Navigator.of(context).pop(h),
            child: Container(
              constraints: const BoxConstraints(minHeight: 44),
              padding: const EdgeInsets.symmetric(horizontal: 12),
              alignment: Alignment.center,
              decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(999), border: Border.all(color: c.border)),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(h.recent ? Icons.history_rounded : (h.isProduct ? Icons.inventory_2_rounded : Icons.restaurant_rounded), size: 14, color: c.fg2),
                const SizedBox(width: 4),
                // 상품: '칙촉 · 롯데웰푸드 · 1회분(30g) 150' (kcal 은 그 단위 1개 값)
                Flexible(child: Txt('${[h.name, ?h.makerLabel, ?h.unitLabel].join(' · ')} ', size: 13)),
                NumText('${h.kcal}', size: 14, color: c.fg2),
              ]),
            ),
          ),
      ]),
      const Txt.cap('kcal 은 1인분 추정치예요(상품은 표시한 1개·1회분 값). 고른 뒤 분량·개수를 바꿀 수 있어요.'),
      ChButton('직접 입력 (이름·kcal)', kind: BtnKind.secondary, icon: Icons.edit_rounded, onPressed: () => Navigator.of(context).pop(_FoodSearchSheet.manual)),
    ], gap: 12));
  }
}
