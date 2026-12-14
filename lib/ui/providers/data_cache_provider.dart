import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:connectivity_plus/connectivity_plus.dart';

import '../../core/service/offline_write_queue.dart';
import '../../data/models/azienda_model.dart';
import '../../data/models/hours_worked_model.dart';

class DataCacheProvider extends ChangeNotifier {
  DataCacheProvider() {
    // Ascolta il ripristino e i cambiamenti della sessione Supabase.
    _authSubscription =
        Supabase.instance.client.auth.onAuthStateChange.listen((data) async {
      if (data.session != null) {
        debugPrint('[DataCacheProvider] Sessione Supabase disponibile');

        await refreshAndGenerate();
      }
    });

    _init();
  }

  StreamSubscription? _authSubscription;

  List<AziendaModel> _aziende = [];
  List<HoursWorkedModel> _hours = [];
  List<Map<String, dynamic>> _deletedShifts = [];

  bool _isLoading = false;
  bool _isGeneratingShifts = false;

  List<AziendaModel> get aziende => _aziende;
  List<HoursWorkedModel> get hours => _hours;
  bool get isLoading => _isLoading;

  // ─── INIT ────────────────────────────────────────────────────────────────

  Future<void> _init() async {
    await refresh();

    if (Supabase.instance.client.auth.currentUser != null) {
      await _generateAutomaticShifts();
    }

    Connectivity().onConnectivityChanged.listen((result) {
      final isConnected = result is List
          ? result.any((r) => r != ConnectivityResult.none)
          : result != ConnectivityResult.none;

      if (isConnected) {
        OfflineWriteQueue.instance.processQueue().then((_) async {
          await refresh();
          await _generateAutomaticShifts();

          debugPrint('[DataCacheProvider] Sincronizzazione completata');
        });
      }
    });
  }

  // ─── REFRESH ─────────────────────────────────────────────────────────────

  Future<void> refresh() async {
    _isLoading = true;
    notifyListeners();

    try {
      final client = Supabase.instance.client;
      final uid = client.auth.currentUser?.id;

      if (uid == null) {
        _aziende.clear();
        _hours.clear();
        _deletedShifts.clear();

        return;
      }

      final results = await Future.wait([
        client.from('aziende').select().eq('user_id', uid),
        client.from('hours_worked').select().eq('user_id', uid),
        client
            .from('deleted_shifts')
            .select('day_key, azienda_uuid')
            .eq('user_id', uid),
      ]);

      _aziende = (results[0] as List)
          .map((e) => AziendaModel.fromSupabase(e as Map<String, dynamic>))
          .toList();

      _hours = (results[1] as List)
          .map((e) => HoursWorkedModel.fromSupabase(e as Map<String, dynamic>))
          .toList();

      _deletedShifts = (results[2] as List)
          .map((e) => e as Map<String, dynamic>)
          .toList();
    } catch (e) {
      debugPrint('[DataCacheProvider] Refresh error: $e');
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  // ─── REFRESH + GENERATE ──────────────────────────────────────────────────

  Future<void> refreshAndGenerate() async {
    await refresh();

    if (Supabase.instance.client.auth.currentUser != null) {
      await _generateAutomaticShifts();
    }
  }

  // ─── AUTOMATIC SHIFTS ───────────────────────────────────────────────────

  Future<void> _generateAutomaticShifts() async {
    // Evita due generazioni contemporanee.
    if (_isGeneratingShifts) return;

    _isGeneratingShifts = true;

    try {
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day);

      bool addedNewShifts = false;

      for (final az in _aziende) {
        final config = az.scheduleConfig;

        if (config['auto_generate'] != true) continue;

        final sinceStr = config['auto_generate_since'] as String?;
        if (sinceStr == null) continue;

        final workDays =
            (config['work_days'] as List?)?.cast<int>() ?? [];

        final startTimeStr = config['start_time'] as String?;
        final endTimeStr = config['end_time'] as String?;
        final lunchBreak = config['lunch_break'] as int? ?? 60;

        if (workDays.isEmpty ||
            startTimeStr == null ||
            endTimeStr == null) {
          continue;
        }

        final parsed = DateTime.parse(sinceStr).toLocal();

        DateTime currentDay =
            DateTime(parsed.year, parsed.month, parsed.day);

        // Include anche il giorno corrente.
        while (!currentDay.isAfter(today)) {
          if (!workDays.contains(currentDay.weekday)) {
            currentDay = currentDay.add(const Duration(days: 1));
            continue;
          }

          final dayKey = DateFormat('yyyy-MM-dd').format(currentDay);

          // Controlla se il turno è stato eliminato manualmente.
          final isBlacklisted = _deletedShifts.any(
            (d) =>
                d['day_key'] == dayKey &&
                d['azienda_uuid'] == az.uuid,
          );

          if (isBlacklisted) {
            currentDay = currentDay.add(const Duration(days: 1));
            continue;
          }

          // Controlla se esiste già un turno per quel giorno.
          final exists = _hours.any((h) {
            final hLocal = h.startTime.toLocal();

            return h.aziendaUuid == az.uuid &&
                hLocal.year == currentDay.year &&
                hLocal.month == currentDay.month &&
                hLocal.day == currentDay.day;
          });

          if (!exists) {
            final sParts = startTimeStr.split(':');
            final eParts = endTimeStr.split(':');

            DateTime sTime = DateTime(
              currentDay.year,
              currentDay.month,
              currentDay.day,
              int.parse(sParts[0]),
              int.parse(sParts[1]),
            );

            DateTime eTime = DateTime(
              currentDay.year,
              currentDay.month,
              currentDay.day,
              int.parse(eParts[0]),
              int.parse(eParts[1]),
            );

            // Gestisce i turni che terminano dopo mezzanotte.
            if (eTime.isBefore(sTime)) {
              eTime = eTime.add(const Duration(days: 1));
            }

            final newShift = HoursWorkedModel.create(
              userId: az.userId,
              aziendaUuid: az.uuid,
              startTime: sTime,
              endTime: eTime,
              lunchBreak: lunchBreak,
              notes: 'Turno generato automaticamente',
            );

            try {
              await Supabase.instance.client
                  .from('hours_worked')
                  .upsert(
                newShift.toSupabase(),
                onConflict: 'uuid',
              );

              _hours.add(newShift);
              addedNewShifts = true;

              debugPrint('✅ Creato turno: $dayKey');
            } on PostgrestException catch (e) {
              debugPrint(
                '[DataCacheProvider] Errore Supabase: ${e.message}',
              );

              if (e.code != '23505') {
                await OfflineWriteQueue.instance.enqueue(
                  table: 'hours_worked',
                  action: 'insert',
                  data: newShift.toSupabase(),
                );
              }
            } catch (e) {
              debugPrint(
                '[DataCacheProvider] Errore creazione turno: $e',
              );

              await OfflineWriteQueue.instance.enqueue(
                table: 'hours_worked',
                action: 'insert',
                data: newShift.toSupabase(),
              );
            }
          }

          currentDay = currentDay.add(const Duration(days: 1));
        }
      }

      if (addedNewShifts) {
        notifyListeners();
      }
    } finally {
      _isGeneratingShifts = false;
    }
  }

  // ─── AZIENDA MUTATIONS ───────────────────────────────────────────────────

  Future<void> saveAzienda(AziendaModel model) async {
    final index = _aziende.indexWhere((e) => e.uuid == model.uuid);

    if (index >= 0) {
      _aziende[index] = model;
    } else {
      _aziende.add(model);
    }

    notifyListeners();

    try {
      await Supabase.instance.client
          .from('aziende')
          .upsert(model.toSupabase());
    } catch (e) {
      await OfflineWriteQueue.instance.enqueue(
        table: 'aziende',
        action: 'insert',
        data: model.toSupabase(),
      );
    }

    await _generateAutomaticShifts();
  }

  // ─── HOURS MUTATIONS ────────────────────────────────────────────────────

  Future<void> saveHour(HoursWorkedModel model) async {
    final index = _hours.indexWhere((e) => e.uuid == model.uuid);

    if (index >= 0) {
      _hours[index] = model;
    } else {
      _hours.add(model);
    }

    notifyListeners();

    try {
      await Supabase.instance.client
          .from('hours_worked')
          .upsert(
        model.toSupabase(),
        onConflict: 'uuid',
      );
    } catch (e) {
      await OfflineWriteQueue.instance.enqueue(
        table: 'hours_worked',
        action: 'insert',
        data: model.toSupabase(),
      );
    }
  }

  // ─── DELETE AZIENDA ──────────────────────────────────────────────────────

  Future<void> deleteAzienda(String uuid) async {
    _aziende.removeWhere((e) => e.uuid == uuid);
    notifyListeners();

    try {
      await Supabase.instance.client
          .from('aziende')
          .delete()
          .eq('uuid', uuid);
    } catch (e) {
      await OfflineWriteQueue.instance.enqueue(
        table: 'aziende',
        action: 'delete',
        data: {'uuid': uuid},
      );
    }
  }

  // ─── DELETE HOUR ─────────────────────────────────────────────────────────

  Future<void> deleteHour(String uuid) async {
    _hours.removeWhere((e) => e.uuid == uuid);
    notifyListeners();

    try {
      await Supabase.instance.client
          .from('hours_worked')
          .delete()
          .eq('uuid', uuid);
    } catch (e) {
      await OfflineWriteQueue.instance.enqueue(
        table: 'hours_worked',
        action: 'delete',
        data: {'uuid': uuid},
      );
    }
  }

  // ─── DISPOSE ─────────────────────────────────────────────────────────────

  @override
  void dispose() {
    _authSubscription?.cancel();
    super.dispose();
  }
}
