import React, { useCallback, useEffect, useMemo, useState } from 'react';
import {
  View,
  Text,
  StyleSheet,
  ScrollView,
  RefreshControl,
  Switch,
  TouchableOpacity,
  Alert,
} from 'react-native';
import Icon from 'react-native-vector-icons/MaterialCommunityIcons';
import { adminSettingsAPI } from '../../config/api';
import colors, { radii } from '../../theme/colors';
import {
  Card,
  SectionTitle,
  Stat,
  Button,
  Chip,
  ChipRow,
  Field,
  Input,
  Badge,
  Loading,
  compact,
  toast,
} from '../ui/kit';

const DEFAULTS = {
  enabled: false,
  badgeText: 'ZAWADI YA KARIBU',
  title: 'Karibu EaMax! 🎉',
  message: 'Umezawadiwa muda wa lisaa 1 kutazama chaneli zote bure',
  buttonText: 'Anza Kutazama Bure',
  durationMinutes: 60,
  showConfetti: true,
};

const DURATION_PRESETS = [
  { label: 'Dak 15', minutes: 15 },
  { label: 'Dak 30', minutes: 30 },
  { label: 'Lisaa 1', minutes: 60 },
  { label: 'Masaa 2', minutes: 120 },
  { label: 'Masaa 6', minutes: 360 },
  { label: 'Masaa 12', minutes: 720 },
  { label: 'Masaa 24', minutes: 1440 },
  { label: 'Siku 3', minutes: 4320 },
];

const UNITS = [
  { key: 'minutes', label: 'Dakika', mult: 1 },
  { key: 'hours', label: 'Masaa', mult: 60 },
  { key: 'days', label: 'Siku', mult: 1440 },
];

const formatSwahiliDuration = (minutes) => {
  const m = Math.max(1, Math.round(Number(minutes) || 60));
  if (m === 60) return 'lisaa 1';
  if (m < 60) return `dakika ${m}`;
  if (m % 1440 === 0) {
    const d = m / 1440;
    return d === 1 ? 'siku 1' : `siku ${d}`;
  }
  if (m % 60 === 0) {
    const h = m / 60;
    return h === 1 ? 'lisaa 1' : `masaa ${h}`;
  }
  const h = Math.floor(m / 60);
  const rem = m % 60;
  return `masaa ${h} na dakika ${rem}`;
};

const decomposeMinutes = (totalMinutes) => {
  const m = Math.max(5, Math.round(Number(totalMinutes) || 60));
  if (m % 1440 === 0) return { amount: String(m / 1440), unit: 'days' };
  if (m % 60 === 0) return { amount: String(m / 60), unit: 'hours' };
  return { amount: String(m), unit: 'minutes' };
};

const WelcomeOfferSection = () => {
  const [loading, setLoading] = useState(true);
  const [refreshing, setRefreshing] = useState(false);
  const [saving, setSaving] = useState(false);
  const [toggling, setToggling] = useState(false);

  const [enabled, setEnabled] = useState(DEFAULTS.enabled);
  const [badgeText, setBadgeText] = useState(DEFAULTS.badgeText);
  const [title, setTitle] = useState(DEFAULTS.title);
  const [message, setMessage] = useState(DEFAULTS.message);
  const [buttonText, setButtonText] = useState(DEFAULTS.buttonText);
  const [showConfetti, setShowConfetti] = useState(DEFAULTS.showConfetti);
  const [durationAmount, setDurationAmount] = useState('1');
  const [durationUnit, setDurationUnit] = useState('hours');
  const [stats, setStats] = useState({
    totalClaimed: 0,
    claimedToday: 0,
    activeNow: 0,
    convertedToPaid: 0,
  });

  const applyResponse = useCallback((res) => {
    const cfg = res?.config || res || {};
    setEnabled(!!cfg.enabled);
    setBadgeText(cfg.badgeText || DEFAULTS.badgeText);
    setTitle(cfg.title || DEFAULTS.title);
    setMessage(cfg.message || DEFAULTS.message);
    setButtonText(cfg.buttonText || DEFAULTS.buttonText);
    setShowConfetti(cfg.showConfetti !== false);
    const dec = decomposeMinutes(cfg.durationMinutes ?? DEFAULTS.durationMinutes);
    setDurationAmount(dec.amount);
    setDurationUnit(dec.unit);
    if (res?.stats) {
      setStats({
        totalClaimed: Number(res.stats.totalClaimed) || 0,
        claimedToday: Number(res.stats.claimedToday) || 0,
        activeNow: Number(res.stats.activeNow) || 0,
        convertedToPaid: Number(res.stats.convertedToPaid) || 0,
      });
    }
  }, []);

  const load = useCallback(async () => {
    try {
      const res = await adminSettingsAPI.getWelcomeOffer();
      applyResponse(res);
    } catch (e) {
      toast(e?.message || 'Imeshindwa kupakia Ofa ya Karibu');
    } finally {
      setLoading(false);
      setRefreshing(false);
    }
  }, [applyResponse]);

  useEffect(() => {
    load();
  }, [load]);

  const durationMinutes = useMemo(() => {
    const mult = UNITS.find((u) => u.key === durationUnit)?.mult || 1;
    const raw = parseInt(durationAmount || '0', 10);
    if (!Number.isFinite(raw) || raw <= 0) return 0;
    return raw * mult;
  }, [durationAmount, durationUnit]);

  const swahiliDuration = useMemo(
    () => formatSwahiliDuration(durationMinutes || 60),
    [durationMinutes],
  );

  const conversionRate = useMemo(() => {
    if (!stats.totalClaimed) return '0%';
    return `${((stats.convertedToPaid / stats.totalClaimed) * 100).toFixed(1)}% walilipia`;
  }, [stats.convertedToPaid, stats.totalClaimed]);

  const selectPreset = (mins) => {
    const dec = decomposeMinutes(mins);
    setDurationAmount(dec.amount);
    setDurationUnit(dec.unit);
  };

  const syncMessageWithDuration = () => {
    const phrase = formatSwahiliDuration(durationMinutes || 60);
    setMessage(`Umezawadiwa muda wa ${phrase} kutazama chaneli zote bure`);
    toast(`Ujumbe umesasishwa kwa ${phrase}`);
  };

  const handleQuickToggle = async (nextVal) => {
    if (toggling) return;
    const prev = enabled;
    setEnabled(nextVal);
    setToggling(true);
    try {
      const res = await adminSettingsAPI.updateWelcomeOffer({ enabled: nextVal });
      applyResponse(res);
      toast(nextVal ? 'Ofa ya Karibu imewashwa' : 'Ofa ya Karibu imezimwa');
    } catch (e) {
      setEnabled(prev);
      toast(e?.message || 'Imeshindwa kubadilisha hali');
    } finally {
      setToggling(false);
    }
  };

  const handleSave = async () => {
    if (!title.trim()) {
      Alert.alert('Thibitisha', 'Tafadhali weka kichwa cha ujumbe.');
      return;
    }
    if (!message.trim()) {
      Alert.alert('Thibitisha', 'Tafadhali weka ujumbe wa Ofa ya Karibu.');
      return;
    }
    if (durationMinutes < 5 || durationMinutes > 43200) {
      Alert.alert('Muda si sahihi', 'Muda unatakiwa kuwa kati ya dakika 5 na siku 30.');
      return;
    }

    setSaving(true);
    try {
      const res = await adminSettingsAPI.updateWelcomeOffer({
        enabled,
        badgeText: badgeText.trim() || DEFAULTS.badgeText,
        title: title.trim(),
        message: message.trim(),
        buttonText: buttonText.trim() || DEFAULTS.buttonText,
        durationMinutes,
        showConfetti,
      });
      applyResponse(res);
      toast('Ofa ya Karibu imehifadhiwa');
    } catch (e) {
      Alert.alert('Imeshindwa kuhifadhi', e?.message || 'Jaribu tena baadaye.');
    } finally {
      setSaving(false);
    }
  };

  const handleResetDefaults = () => {
    setBadgeText(DEFAULTS.badgeText);
    setTitle(DEFAULTS.title);
    setMessage(DEFAULTS.message);
    setButtonText(DEFAULTS.buttonText);
    setShowConfetti(true);
    setDurationAmount('1');
    setDurationUnit('hours');
    toast('Chaguo-msingi zimerejeshwa (gusa Hifadhi)');
  };

  if (loading) return <Loading />;

  return (
    <ScrollView
      style={{ flex: 1 }}
      contentContainerStyle={styles.page}
      showsVerticalScrollIndicator={false}
      refreshControl={
        <RefreshControl
          refreshing={refreshing}
          onRefresh={() => {
            setRefreshing(true);
            load();
          }}
          tintColor={colors.accent}
        />
      }>
      {/* Master Power Card */}
      <Card style={[styles.powerCard, enabled && styles.powerCardActive]}>
        <View style={styles.powerTop}>
          <View style={[styles.powerIcon, enabled && styles.powerIconActive]}>
            <Icon
              name={enabled ? 'party-popper' : 'gift-off-outline'}
              size={24}
              color={enabled ? colors.accent : colors.textMuted}
            />
          </View>
          <View style={{ flex: 1 }}>
            <View style={{ flexDirection: 'row', alignItems: 'center', gap: 8 }}>
              <Text style={styles.powerTitle}>Ofa ya Karibu</Text>
              <Badge label={enabled ? 'IMEWASHWA' : 'IMEZIMWA'} tone={enabled ? 'success' : 'neutral'} />
            </View>
            <Text style={styles.powerSub}>
              {enabled
                ? `Wateja wapya wanapata ${swahiliDuration} bure na shamrashamra za maua 🎉 mara ya kwanza wanapofungua app.`
                : 'Washa ili kutuma ofa kwa wateja wapya.'}
            </Text>
          </View>
          <Switch
            value={enabled}
            onValueChange={handleQuickToggle}
            disabled={toggling}
            trackColor={{ false: colors.borderStrong, true: colors.accentDim }}
            thumbColor={enabled ? colors.accent : colors.textMuted}
          />
        </View>
      </Card>

      {/* Performance Stats */}
      <SectionTitle title="Takwimu za ofa" />
      <View style={styles.grid}>
        <Stat label="Waliopata jumla" value={compact(stats.totalClaimed)} icon="gift-outline" />
        <Stat label="Leo" value={compact(stats.claimedToday)} icon="calendar-today" />
      </View>
      <View style={[styles.grid, { marginTop: 10 }]}>
        <Stat label="Wanaotumia sasa" value={compact(stats.activeNow)} icon="timer-sand" />
        <Stat
          label="Walionunua kifurushi"
          value={compact(stats.convertedToPaid)}
          hint={conversionRate}
          icon="crown-outline"
        />
      </View>

      {/* Duration Studio */}
      <SectionTitle title="Muda wa kutazama bure" />
      <Card>
        <Text style={styles.helperText}>Chaguo za haraka</Text>
        <View style={{ marginTop: 8, marginBottom: 14 }}>
          <ChipRow>
            {DURATION_PRESETS.map((p) => (
              <Chip
                key={p.minutes}
                label={p.label}
                active={durationMinutes === p.minutes}
                onPress={() => selectPreset(p.minutes)}
              />
            ))}
          </ChipRow>
        </View>

        <View style={styles.customRow}>
          <View style={{ flex: 1 }}>
            <Field label="Weka muda wako">
              <Input
                value={durationAmount}
                onChangeText={(v) => setDurationAmount(v.replace(/[^0-9]/g, ''))}
                keyboardType="number-pad"
                placeholder="1"
              />
            </Field>
          </View>
          <View style={styles.unitWrap}>
            {UNITS.map((u) => {
              const active = durationUnit === u.key;
              return (
                <TouchableOpacity
                  key={u.key}
                  onPress={() => setDurationUnit(u.key)}
                  style={[styles.unitBtn, active && styles.unitBtnActive]}>
                  <Text style={[styles.unitBtnText, active && styles.unitBtnTextActive]}>
                    {u.label}
                  </Text>
                </TouchableOpacity>
              );
            })}
          </View>
        </View>

        <View style={styles.durationSummary}>
          <Icon name="clock-check-outline" size={16} color={colors.accent} />
          <Text style={styles.durationSummaryText}>
            Inatoa <Text style={{ color: colors.textPrimary, fontWeight: '700' }}>{swahiliDuration}</Text> (dakika {durationMinutes || 0}) · Mara 1 kwa kila simu
          </Text>
        </View>
      </Card>

      {/* Message & Copy Studio */}
      <SectionTitle title="Ujumbe wa ofa" action="Rejesha chaguo-msingi" onAction={handleResetDefaults} />
      <Card>
        <Field label="Kibandiko cha juu">
          <Input
            value={badgeText}
            onChangeText={setBadgeText}
            placeholder="ZAWADI YA KARIBU"
            maxLength={48}
          />
        </Field>

        <Field label="Kichwa cha ujumbe">
          <Input
            value={title}
            onChangeText={setTitle}
            placeholder="Karibu EaMax! 🎉"
            maxLength={80}
          />
        </Field>

        <View style={styles.msgHeaderRow}>
          <Text style={styles.fieldLabel}>Ujumbe kwa mteja mpya</Text>
          <TouchableOpacity onPress={syncMessageWithDuration} style={styles.syncPill}>
            <Icon name="auto-fix" size={13} color={colors.accent} />
            <Text style={styles.syncPillText}>Tumia {swahiliDuration}</Text>
          </TouchableOpacity>
        </View>
        <Input
          value={message}
          onChangeText={setMessage}
          placeholder="Umezawadiwa muda wa lisaa 1 kutazama chaneli zote bure"
          multiline
          maxLength={400}
          style={{ marginBottom: 14 }}
        />

        <Field label="Maandishi ya kitufe">
          <Input
            value={buttonText}
            onChangeText={setButtonText}
            placeholder="Anza Kutazama Bure"
            maxLength={48}
          />
        </Field>

        <View style={styles.switchRow}>
          <View style={{ flex: 1 }}>
            <Text style={styles.switchTitle}>Lipua maua 🎉 na shamrashamra</Text>
            <Text style={styles.switchSub}>Onyesha maua na karatasi zinazolipuka wakati ofa inapofunguka</Text>
          </View>
          <Switch
            value={showConfetti}
            onValueChange={setShowConfetti}
            trackColor={{ false: colors.borderStrong, true: colors.accentDim }}
            thumbColor={showConfetti ? colors.accent : colors.textMuted}
          />
        </View>
      </Card>

      {/* Live Preview */}
      <SectionTitle title="Mwonekano kwa mtumiaji" />
      <View style={styles.previewShell}>
        <View style={styles.previewBadge}>
          <Text style={styles.previewBadgeText}>{(badgeText || DEFAULTS.badgeText).toUpperCase()}</Text>
        </View>
        <View style={styles.previewOrb}>
          <Text style={{ fontSize: 30 }}>{showConfetti ? '🎉' : '🎁'}</Text>
        </View>
        <Text style={styles.previewTitle}>{title || DEFAULTS.title}</Text>
        <View style={styles.previewTimerPill}>
          <Icon name="timer-outline" size={14} color={colors.success} />
          <Text style={styles.previewTimerText}>{swahiliDuration.toUpperCase()} BURE</Text>
        </View>
        <Text style={styles.previewMessage}>{message || DEFAULTS.message}</Text>
        <View style={styles.previewBtn}>
          <Icon name="play" size={16} color={colors.onAccent} />
          <Text style={styles.previewBtnText}>{buttonText || DEFAULTS.buttonText}</Text>
        </View>
      </View>

      <View style={{ marginTop: 18 }}>
        <Button
          label="Hifadhi Ofa ya Karibu"
          icon="content-save-outline"
          onPress={handleSave}
          loading={saving}
        />
      </View>
      <View style={{ height: 32 }} />
    </ScrollView>
  );
};

const styles = StyleSheet.create({
  page: { padding: 16, paddingTop: 4 },
  powerCard: { borderColor: colors.border },
  powerCardActive: { borderColor: colors.accent },
  powerTop: { flexDirection: 'row', alignItems: 'center', gap: 12 },
  powerIcon: {
    width: 44,
    height: 44,
    borderRadius: 14,
    backgroundColor: colors.panelMuted,
    alignItems: 'center',
    justifyContent: 'center',
  },
  powerIconActive: { backgroundColor: colors.accentDim },
  powerTitle: { color: colors.textPrimary, fontSize: 16, fontWeight: '800' },
  powerSub: { color: colors.textSecondary, fontSize: 12, marginTop: 4, lineHeight: 17 },
  grid: { flexDirection: 'row', gap: 10 },
  helperText: { color: colors.textSecondary, fontSize: 12, fontWeight: '600' },
  customRow: { flexDirection: 'row', alignItems: 'flex-end', gap: 10 },
  unitWrap: {
    flexDirection: 'row',
    backgroundColor: colors.panelMuted,
    borderRadius: radii.md,
    borderWidth: 1,
    borderColor: colors.border,
    padding: 3,
    marginBottom: 14,
  },
  unitBtn: { paddingHorizontal: 10, paddingVertical: 10, borderRadius: radii.sm },
  unitBtnActive: { backgroundColor: colors.accent },
  unitBtnText: { color: colors.textSecondary, fontSize: 12, fontWeight: '700' },
  unitBtnTextActive: { color: colors.onAccent },
  durationSummary: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 8,
    padding: 10,
    borderRadius: radii.md,
    backgroundColor: colors.panelMuted,
    borderWidth: 1,
    borderColor: colors.borderSoft,
  },
  durationSummaryText: { color: colors.textSecondary, fontSize: 12, flex: 1 },
  msgHeaderRow: {
    flexDirection: 'row',
    justifyContent: 'space-between',
    alignItems: 'center',
    marginBottom: 6,
  },
  fieldLabel: { color: colors.textSecondary, fontSize: 12, fontWeight: '600' },
  syncPill: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 5,
    paddingHorizontal: 10,
    paddingVertical: 4,
    borderRadius: radii.pill,
    backgroundColor: colors.accentDim,
  },
  syncPillText: { color: colors.accent, fontSize: 11, fontWeight: '700' },
  switchRow: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 12,
    paddingTop: 4,
  },
  switchTitle: { color: colors.textPrimary, fontSize: 14, fontWeight: '600' },
  switchSub: { color: colors.textMuted, fontSize: 12, marginTop: 2 },
  previewShell: {
    alignItems: 'center',
    padding: 20,
    borderRadius: 22,
    backgroundColor: '#0e1726',
    borderWidth: 1.2,
    borderColor: 'rgba(251, 191, 36, 0.45)',
  },
  previewBadge: {
    paddingHorizontal: 12,
    paddingVertical: 4,
    borderRadius: 999,
    backgroundColor: '#f59e0b',
  },
  previewBadgeText: { color: '#fff', fontSize: 10, fontWeight: '900', letterSpacing: 1 },
  previewOrb: {
    width: 64,
    height: 64,
    borderRadius: 32,
    backgroundColor: 'rgba(251, 191, 36, 0.18)',
    borderWidth: 1.5,
    borderColor: '#fbbf24',
    alignItems: 'center',
    justifyContent: 'center',
    marginTop: 14,
  },
  previewTitle: {
    color: '#fff',
    fontSize: 19,
    fontWeight: '800',
    marginTop: 12,
    textAlign: 'center',
  },
  previewTimerPill: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 6,
    marginTop: 10,
    paddingHorizontal: 12,
    paddingVertical: 5,
    borderRadius: 10,
    backgroundColor: 'rgba(52, 211, 153, 0.14)',
    borderWidth: 1,
    borderColor: 'rgba(52, 211, 153, 0.4)',
  },
  previewTimerText: { color: colors.success, fontSize: 11, fontWeight: '800', letterSpacing: 0.6 },
  previewMessage: {
    color: '#e2e8f0',
    fontSize: 13.5,
    textAlign: 'center',
    lineHeight: 20,
    marginTop: 10,
    paddingHorizontal: 8,
  },
  previewBtn: {
    flexDirection: 'row',
    alignItems: 'center',
    justifyContent: 'center',
    gap: 6,
    width: '100%',
    height: 44,
    borderRadius: 14,
    backgroundColor: colors.accent,
    marginTop: 16,
  },
  previewBtnText: { color: colors.onAccent, fontSize: 14, fontWeight: '800' },
});

export default WelcomeOfferSection;
