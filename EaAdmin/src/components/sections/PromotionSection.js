import React, { useCallback, useEffect, useState } from 'react';
import {
  View,
  Text,
  StyleSheet,
  ScrollView,
  TouchableOpacity,
  TextInput,
  Modal,
  ActivityIndicator,
  RefreshControl,
  Switch,
  Alert,
} from 'react-native';
import Icon from 'react-native-vector-icons/MaterialCommunityIcons';
import { adminPromotionsAPI } from '../../config/api';

const PRIORITY_LABELS = { 1: 'Critical', 2: 'High', 3: 'Medium', 4: 'Low' };

const TYPES = [
  { id: 'ofa', label: 'Ofa (Free / Discount)', icon: 'tag-heart-outline', color: '#a3e635' },
  { id: 'picha', label: 'Picha', icon: 'image-outline', color: '#60a5fa' },
  { id: 'ujumbe', label: 'Ujumbe', icon: 'message-text-outline', color: '#a78bfa' },
  { id: 'tangazo', label: 'Tangazo', icon: 'bullhorn-outline', color: '#fbbf24' },
];

const OFFER_KINDS = [
  {
    id: 'discount',
    label: 'Punguzo',
    sub: 'Badala ya bei ya zamani lipa bei ya ofa',
    icon: 'sale',
    color: '#a3e635',
  },
  {
    id: 'free',
    label: 'Chaneli Bure',
    sub: 'Mtumiaji adake atazame bure',
    icon: 'gift-outline',
    color: '#34d399',
  },
];

const STAY_UNITS = [
  { id: 'minutes', label: 'Dakika', placeholder: 'mf. 40' },
  { id: 'hours', label: 'Masaa', placeholder: 'mf. 2' },
  { id: 'days', label: 'Siku', placeholder: 'mf. 1' },
  { id: 'weeks', label: 'Wiki', placeholder: 'mf. 1' },
];

const ACCESS_DURATION_UNITS = [
  { id: 'minutes', label: 'Dakika', placeholder: 'mf. 30' },
  { id: 'hours', label: 'Masaa', placeholder: 'mf. 2' },
  { id: 'days', label: 'Siku', placeholder: 'mf. 7' },
  { id: 'weeks', label: 'Wiki', placeholder: 'mf. 2' },
  { id: 'months', label: 'Miezi', placeholder: 'mf. 1' },
];

const SHOW_MODES = [
  { id: 'every_launch', label: 'Kila ufunguaji' },
  { id: 'daily', label: 'Mara kwa siku' },
  { id: 'once', label: 'Mara moja' },
];

const TARGETS = [
  { id: 'all', label: 'Wote' },
  { id: 'free', label: 'Bure & Expired' },
  { id: 'premium', label: 'Premium' },
];

const normalizeType = (t) => {
  const m = { image: 'picha', text: 'ujumbe', announcement: 'tangazo', force_update: 'tangazo' };
  return m[t] || t || 'ujumbe';
};

const typeMeta = (id) => TYPES.find((t) => t.id === id) || TYPES[0];

const unitToMinutes = (value, unit) => {
  const v = Math.max(1, Math.floor(Number(value) || 1));
  switch (unit) {
    case 'minutes':
      return v;
    case 'hours':
      return v * 60;
    case 'weeks':
      return v * 7 * 24 * 60;
    case 'months':
      return v * 30 * 24 * 60;
    case 'days':
    default:
      return v * 24 * 60;
  }
};

const unitToApproxDays = (value, unit) => {
  const v = Math.max(1, Math.floor(Number(value) || 1));
  switch (unit) {
    case 'minutes':
      return Math.max(1, Math.ceil(v / 1440));
    case 'hours':
      return Math.max(1, Math.ceil(v / 24));
    case 'weeks':
      return v * 7;
    case 'months':
      return v * 30;
    case 'days':
    default:
      return v;
  }
};

const inferStayFromEndsAt = (endsAt) => {
  if (!endsAt) return { value: '1', unit: 'days' };
  const diffMs = new Date(endsAt).getTime() - Date.now();
  if (!Number.isFinite(diffMs) || diffMs <= 0) return { value: '1', unit: 'days' };
  const mins = Math.max(1, Math.round(diffMs / 60000));
  if (mins % (7 * 1440) === 0) return { value: String(mins / (7 * 1440)), unit: 'weeks' };
  if (mins % 1440 === 0) return { value: String(mins / 1440), unit: 'days' };
  if (mins >= 60 && mins % 60 === 0) return { value: String(mins / 60), unit: 'hours' };
  if (mins >= 1440) return { value: String(Math.round(mins / 1440)), unit: 'days' };
  if (mins >= 60) return { value: String(Math.round(mins / 60)), unit: 'hours' };
  return { value: String(mins), unit: 'minutes' };
};

const formatDurationSw = (value, unit) => {
  const v = Number(value) || 0;
  if (v <= 0) return '';
  switch (unit) {
    case 'minutes':
      return v === 1 ? 'dakika 1' : `dakika ${v}`;
    case 'hours':
      return v === 1 ? 'saa 1' : `masaa ${v}`;
    case 'weeks':
      return v === 1 ? 'wiki 1' : `wiki ${v}`;
    case 'months':
      return v === 1 ? 'mwezi 1' : `miezi ${v}`;
    case 'days':
    default:
      return v === 1 ? 'siku 1' : `siku ${v}`;
  }
};

const formatRemainingTime = (endsAt) => {
  if (!endsAt) return '';
  const diffMs = new Date(endsAt).getTime() - Date.now();
  if (!Number.isFinite(diffMs) || diffMs <= 0) return 'Imekwisha muda';
  const totalMins = Math.ceil(diffMs / 60000);
  if (totalMins < 60) return `Zimebaki dak ${totalMins}`;
  const hours = Math.floor(totalMins / 60);
  const remMins = totalMins % 60;
  if (hours < 24) return remMins > 0 ? `Zimebaki saa ${hours} dak ${remMins}` : `Zimebaki saa ${hours}`;
  const days = Math.floor(hours / 24);
  const remHours = hours % 24;
  return remHours > 0 ? `Zimebaki siku ${days} saa ${remHours}` : `Zimebaki siku ${days}`;
};

const formatTsh = (n) => `Tsh ${(Number(n) || 0).toLocaleString('en-US')}`;

const emptyForm = (initialType = 'ofa') => {
  const isOfa = initialType === 'ofa';
  return {
    title: '',
    description: '',
    imageUrl: '',
    buttonText: isOfa ? 'Daka Ofa Sasa' : 'Fungua',
    buttonUrl: '',
    type: initialType,
    priority: isOfa ? 1 : 3,
    isActive: true,
    showMode: 'every_launch',
    targetAudience: isOfa ? 'free' : 'all',
    backgroundStyle: 'dark_glass',
    offerKind: 'discount',
    offerOriginalAmountTsh: '5000',
    offerAmountTsh: '2500',
    offerDurationValue: '7',
    offerDurationUnit: 'days',
    offerStayValue: '1',
    offerStayUnit: 'days',
    hasQuotaLimit: true,
    offerMaxClaims: '200',
  };
};

const PromotionSection = () => {
  const [stats, setStats] = useState(null);
  const [items, setItems] = useState([]);
  const [loading, setLoading] = useState(true);
  const [refreshing, setRefreshing] = useState(false);
  const [modalOpen, setModalOpen] = useState(false);
  const [typePickerOpen, setTypePickerOpen] = useState(false);
  const [editing, setEditing] = useState(null);
  const [form, setForm] = useState(emptyForm('ofa'));
  const [saving, setSaving] = useState(false);

  const load = useCallback(async () => {
    try {
      const [s, list] = await Promise.all([
        adminPromotionsAPI.getStats(),
        adminPromotionsAPI.list(),
      ]);
      setStats(s || {});
      setItems(Array.isArray(list) ? list : []);
    } catch (e) {
      Alert.alert('Hitilafu', e?.message || 'Imeshindwa kupakia');
    } finally {
      setLoading(false);
      setRefreshing(false);
    }
  }, []);

  useEffect(() => {
    load();
  }, [load]);

  const openCreate = (initialType = 'ofa') => {
    setEditing(null);
    setForm(emptyForm(initialType));
    setModalOpen(true);
  };

  const openEdit = (item) => {
    setEditing(item);
    const type = normalizeType(item.type);
    const kind = item.offerKind === 'free' ? 'free' : 'discount';
    const stay = inferStayFromEndsAt(item.offerEndsAt);
    setForm({
      title: item.title || '',
      description: item.description || '',
      imageUrl: item.imageUrl || '',
      buttonText: item.buttonText || (type === 'ofa' ? 'Daka Ofa Sasa' : 'Fungua'),
      buttonUrl: item.buttonUrl || '',
      type,
      priority: item.priority || 3,
      isActive: item.isActive !== false,
      showMode: item.showMode || 'every_launch',
      targetAudience: type === 'ofa' ? 'free' : item.targetAudience || 'all',
      backgroundStyle: 'dark_glass',
      offerKind: kind,
      offerOriginalAmountTsh: item.offerOriginalAmountTsh ? String(item.offerOriginalAmountTsh) : '',
      offerAmountTsh: item.offerAmountTsh != null ? String(item.offerAmountTsh) : '',
      offerDurationValue: String(item.offerDurationValue ?? item.offerPeriodDays ?? 7),
      offerDurationUnit: item.offerDurationUnit || 'days',
      offerStayValue: stay.value,
      offerStayUnit: stay.unit,
      hasQuotaLimit: !!(item.offerMaxClaims && Number(item.offerMaxClaims) > 0),
      offerMaxClaims: item.offerMaxClaims ? String(item.offerMaxClaims) : '',
    });
    setModalOpen(true);
  };

  const buildPayload = () => {
    const type = form.type;
    const isOfa = type === 'ofa';
    const payload = {
      title: form.title.trim(),
      description: form.description.trim(),
      imageUrl: type === 'picha' ? form.imageUrl.trim() || null : null,
      buttonText: isOfa
        ? form.offerKind === 'free'
          ? 'Daka Ofa Bure'
          : 'Daka Ofa Sasa'
        : type === 'tangazo'
          ? form.buttonText.trim() || 'Fungua'
          : '',
      buttonUrl: type === 'tangazo' ? form.buttonUrl.trim() || null : null,
      type,
      priority: isOfa ? 1 : Number(form.priority) || 3,
      isActive: !!form.isActive,
      showMode: isOfa ? 'every_launch' : form.showMode,
      targetAudience: isOfa ? 'free' : form.targetAudience,
      targetMaxVersion: null,
      targetMinVersion: null,
      backgroundStyle: 'dark_glass',
    };

    if (isOfa) {
      const kind = form.offerKind === 'free' ? 'free' : 'discount';
      const durVal = Math.max(1, Math.floor(Number(form.offerDurationValue) || 1));
      const durUnit = form.offerDurationUnit || 'days';
      const stayVal = Math.max(1, Math.floor(Number(form.offerStayValue) || 1));
      const stayUnit = form.offerStayUnit || 'days';
      const stayMins = unitToMinutes(stayVal, stayUnit);
      const endsIso = new Date(Date.now() + stayMins * 60 * 1000).toISOString();
      const maxClaimsNum = form.hasQuotaLimit ? Number(form.offerMaxClaims) : 0;

      payload.offerKind = kind;
      payload.offerDurationValue = durVal;
      payload.offerDurationUnit = durUnit;
      payload.offerPeriodDays = unitToApproxDays(durVal, durUnit);
      payload.offerStayValue = stayVal;
      payload.offerStayUnit = stayUnit;
      payload.offerCountdownMinutes = stayMins;
      payload.offerEndsAt = endsIso;
      payload.offerMaxClaims =
        Number.isFinite(maxClaimsNum) && maxClaimsNum > 0 ? Math.floor(maxClaimsNum) : null;

      if (kind === 'discount') {
        const origNum = Number(form.offerOriginalAmountTsh);
        payload.offerAmountTsh = Math.floor(Number(form.offerAmountTsh) || 0);
        payload.offerOriginalAmountTsh =
          Number.isFinite(origNum) && origNum > 0 ? Math.floor(origNum) : null;
      } else {
        payload.offerAmountTsh = 0;
        payload.offerOriginalAmountTsh = null;
      }
    }
    return payload;
  };

  const handleSave = async () => {
    if (!form.title.trim()) {
      Alert.alert('Thibitisha', 'Weka jina la ofa au tangazo');
      return;
    }
    if (form.type === 'picha' && !form.imageUrl.trim()) {
      Alert.alert('Thibitisha', 'Weka URL ya picha');
      return;
    }
    if (form.type === 'ofa') {
      if (!(Number(form.offerDurationValue) > 0)) {
        Alert.alert('Thibitisha', 'Weka muda wa ofa (mf. 40, 2, 7)');
        return;
      }
      if (!(Number(form.offerStayValue) > 0)) {
        Alert.alert('Thibitisha', 'Weka muda wa ofa kukaa hewani (mf. 1 siku, 2 masaa, 40 dakika)');
        return;
      }
      if (form.hasQuotaLimit && !(Number(form.offerMaxClaims) > 0)) {
        Alert.alert('Thibitisha', 'Weka idadi ya watu wa kudaka ofa (mf. 200)');
        return;
      }
      if (form.offerKind === 'discount') {
        const offerPrice = Number(form.offerAmountTsh);
        const origPrice = Number(form.offerOriginalAmountTsh);
        if (!(offerPrice >= 100)) {
          Alert.alert('Thibitisha', 'Weka bei ya ofa (angalau Tsh 100)');
          return;
        }
        if (form.offerOriginalAmountTsh.trim() && !(origPrice > offerPrice)) {
          Alert.alert('Thibitisha', 'Bei ya kawaida lazima iwe kubwa kuliko bei ya ofa');
          return;
        }
      }
    }

    setSaving(true);
    try {
      const payload = buildPayload();
      if (editing?.id) {
        await adminPromotionsAPI.update(editing.id, payload);
      } else {
        await adminPromotionsAPI.create(payload);
      }
      setModalOpen(false);
      await load();
    } catch (e) {
      const raw = String(e?.message || 'Haijahifadhiwa');
      if (raw.includes('offerAmountTsh') && form.offerKind === 'free') {
        Alert.alert(
          'Deploy Backend Kwanza',
          'Seva ya Railway bado ina toleo la zamani. Push/deploy backend ili ofa za bure na mipangilio mipya ifanye kazi.',
        );
      } else {
        Alert.alert('Imeshindwa', raw);
      }
    } finally {
      setSaving(false);
    }
  };

  const handleDelete = (item) => {
    Alert.alert('Futa', `Futa "${item.title}"?`, [
      { text: 'Ghairi', style: 'cancel' },
      {
        text: 'Futa',
        style: 'destructive',
        onPress: async () => {
          try {
            await adminPromotionsAPI.remove(item.id);
            await load();
          } catch (e) {
            Alert.alert('Hitilafu', e?.message || 'Imeshindwa');
          }
        },
      },
    ]);
  };

  const handleToggle = async (item) => {
    try {
      await adminPromotionsAPI.toggle(item.id, !item.isActive);
      await load();
    } catch (e) {
      Alert.alert('Hitilafu', e?.message || 'Imeshindwa');
    }
  };

  const setField = (key, value) => setForm((f) => ({ ...f, [key]: value }));

  const onTypeSelect = (id) => {
    setForm((f) => ({
      ...f,
      type: id,
      targetAudience: id === 'ofa' ? 'free' : f.targetAudience,
      showMode: id === 'ofa' ? 'every_launch' : f.showMode,
      priority: id === 'ofa' ? 1 : f.priority,
    }));
    setTypePickerOpen(false);
  };

  if (loading) {
    return (
      <View style={styles.centered}>
        <ActivityIndicator size="large" color="#a3e635" />
      </View>
    );
  }

  const selectedType = typeMeta(form.type);
  const origVal = Number(form.offerOriginalAmountTsh) || 0;
  const offerVal = Number(form.offerAmountTsh) || 0;
  const discountPct =
    form.offerKind === 'discount' && origVal > offerVal && origVal > 0
      ? Math.round(((origVal - offerVal) / origVal) * 100)
      : 0;

  return (
    <View style={styles.wrap}>
      <ScrollView
        refreshControl={
          <RefreshControl
            refreshing={refreshing}
            onRefresh={() => {
              setRefreshing(true);
              load();
            }}
          />
        }
        contentContainerStyle={styles.scroll}>
        <View style={styles.statsRow}>
          <StatCard label="Ofa Hai" value={stats?.activePromotions} icon="lightning-bolt" color="#a3e635" />
          <StatCard label="Wamedaka" value={stats?.totalClaims ?? 0} icon="gift-open-outline" color="#34d399" />
        </View>
        <View style={styles.statsRow}>
          <StatCard label="Views" value={stats?.totalViews} icon="eye-outline" color="#60a5fa" />
          <StatCard label="CTR" value={`${stats?.ctrPercent ?? 0}%`} icon="chart-line" color="#a78bfa" />
        </View>

        <View style={styles.actionRow}>
          <TouchableOpacity
            style={[styles.primaryBtn, { flex: 1.35 }]}
            onPress={() => openCreate('ofa')}
            activeOpacity={0.85}>
            <Icon name="tag-heart-outline" size={20} color="#020617" />
            <Text style={styles.primaryBtnText}>Tengeneza Ofa</Text>
          </TouchableOpacity>
          <TouchableOpacity
            style={[styles.secondaryBtn, { flex: 1 }]}
            onPress={() => openCreate('ujumbe')}
            activeOpacity={0.85}>
            <Icon name="bullhorn-outline" size={18} color="#e2e8f0" />
            <Text style={styles.secondaryBtnText}>Tangazo</Text>
          </TouchableOpacity>
        </View>

        {items.length === 0 ? (
          <Text style={styles.empty}>Hakuna ofa au matangazo bado.</Text>
        ) : (
          items.map((item) => {
            const normType = normalizeType(item.type);
            const t = typeMeta(normType);
            const isOfa = normType === 'ofa';
            const isFreeOffer = isOfa && item.offerKind === 'free';
            const maxC = Number(item.offerMaxClaims) || 0;
            const claimedC = Number(item.offerClaimsCount) || 0;
            const remC = maxC > 0 ? Math.max(0, maxC - claimedC) : null;
            const progressPct = maxC > 0 ? Math.min(100, Math.round((claimedC / maxC) * 100)) : 0;

            return (
              <View key={String(item.id)} style={[styles.card, isOfa && styles.ofaCard]}>
                <View style={styles.badgeRow}>
                  <View style={[styles.typeBadge, { backgroundColor: `${t.color}20` }]}>
                    <Icon name={isFreeOffer ? 'gift-outline' : t.icon} size={14} color={t.color} />
                    <Text style={[styles.typeBadgeText, { color: t.color }]}>
                      {isOfa ? (isFreeOffer ? 'OFA BURE' : 'OFA PUNGUZO') : t.label}
                    </Text>
                  </View>
                  {isOfa ? (
                    <View style={styles.audiencePill}>
                      <Text style={styles.audiencePillText}>Free & Expired</Text>
                    </View>
                  ) : null}
                  {item.isExpired ? (
                    <View style={styles.closedPill}>
                      <Text style={styles.closedPillText}>IMEISHA</Text>
                    </View>
                  ) : item.isExhausted ? (
                    <View style={styles.closedPill}>
                      <Text style={styles.closedPillText}>ZIMEJAA</Text>
                    </View>
                  ) : null}
                </View>

                <View style={styles.cardTop}>
                  <View style={{ flex: 1 }}>
                    <Text style={styles.cardTitle}>{item.title}</Text>
                    {item.description ? (
                      <Text style={styles.cardDesc} numberOfLines={2}>
                        {item.description}
                      </Text>
                    ) : null}

                    {isOfa ? (
                      <View style={styles.offerSummaryBox}>
                        {isFreeOffer ? (
                          <Text style={styles.offerFreeLine}>
                            BURE ·{' '}
                            {formatDurationSw(
                              item.offerDurationValue ?? item.offerPeriodDays,
                              item.offerDurationUnit,
                            )}
                          </Text>
                        ) : (
                          <Text style={styles.offerLine}>
                            {item.offerOriginalAmountTsh ? (
                              <Text style={styles.strikeText}>
                                {formatTsh(item.offerOriginalAmountTsh)}{' '}
                              </Text>
                            ) : null}
                            {formatTsh(item.offerAmountTsh)} ·{' '}
                            {formatDurationSw(
                              item.offerDurationValue ?? item.offerPeriodDays,
                              item.offerDurationUnit,
                            )}
                          </Text>
                        )}

                        {item.offerEndsAt ? (
                          <Text style={styles.offerMetaLine}>
                            {formatRemainingTime(item.offerEndsAt)}
                          </Text>
                        ) : null}

                        {maxC > 0 ? (
                          <View style={styles.quotaWrap}>
                            <View style={styles.quotaHeader}>
                              <Text style={styles.quotaText}>
                                Wamedaka {claimedC} / {maxC}
                              </Text>
                              <Text style={[styles.quotaRem, remC === 0 && { color: '#f87171' }]}>
                                Zimebaki {remC}
                              </Text>
                            </View>
                            <View style={styles.progressBg}>
                              <View style={[styles.progressFill, { width: `${progressPct}%` }]} />
                            </View>
                          </View>
                        ) : (
                          <Text style={styles.offerMetaLine}>Wamedaka: {claimedC} · Bila kikomo</Text>
                        )}
                      </View>
                    ) : null}

                    <Text style={styles.cardStats}>
                      {item.viewsCount} views · {item.clicksCount} bofya
                    </Text>
                  </View>
                  <Switch
                    value={!!item.isActive}
                    onValueChange={() => handleToggle(item)}
                    trackColor={{ true: '#a3e635' }}
                  />
                </View>

                <View style={styles.cardActions}>
                  <TouchableOpacity onPress={() => openEdit(item)} style={styles.iconBtn}>
                    <Icon name="pencil-outline" size={20} color="#cbd5e1" />
                  </TouchableOpacity>
                  <TouchableOpacity onPress={() => handleDelete(item)} style={styles.iconBtn}>
                    <Icon name="delete-outline" size={20} color="#f87171" />
                  </TouchableOpacity>
                </View>
              </View>
            );
          })
        )}
      </ScrollView>

      <Modal
        visible={modalOpen}
        animationType="slide"
        transparent
        onRequestClose={() => setModalOpen(false)}>
        <View style={styles.modalBackdrop}>
          <View style={styles.modalSheet}>
            <ScrollView keyboardShouldPersistTaps="handled" showsVerticalScrollIndicator={false}>
              <View style={styles.modalHeader}>
                <Text style={styles.modalTitle}>
                  {editing ? 'Hariri' : form.type === 'ofa' ? 'Ofa Mpya' : 'Tangazo Jipya'}
                </Text>
                <TouchableOpacity onPress={() => setModalOpen(false)} style={styles.closeModalBtn}>
                  <Icon name="close" size={20} color="#94a3b8" />
                </TouchableOpacity>
              </View>

              {!editing ? (
                <>
                  <Text style={styles.label}>Aina</Text>
                  <TouchableOpacity
                    style={styles.typeSelect}
                    onPress={() => setTypePickerOpen(true)}
                    activeOpacity={0.85}>
                    <View
                      style={[styles.typeSelectIcon, { backgroundColor: `${selectedType.color}22` }]}>
                      <Icon name={selectedType.icon} size={20} color={selectedType.color} />
                    </View>
                    <Text style={styles.typeSelectLabel}>{selectedType.label}</Text>
                    <Icon name="chevron-down" size={20} color="#94a3b8" />
                  </TouchableOpacity>
                </>
              ) : null}

              <Field
                label={form.type === 'ofa' ? 'Jina la Ofa *' : 'Kichwa *'}
                value={form.title}
                onChangeText={(v) => setField('title', v)}
                placeholder={form.type === 'ofa' ? 'mf. Ofa ya Wikiendi' : ''}
              />
              <Field
                label="Maelezo mafupi (hiari)"
                value={form.description}
                onChangeText={(v) => setField('description', v)}
                placeholder={form.type === 'ofa' ? 'mf. Wahi kabla nafasi hazijaisha' : ''}
                multiline
              />

              {form.type === 'picha' ? (
                <Field
                  label="URL ya picha"
                  value={form.imageUrl}
                  onChangeText={(v) => setField('imageUrl', v)}
                  placeholder="https://..."
                />
              ) : null}

              {form.type === 'tangazo' ? (
                <>
                  <Field
                    label="Maandishi ya kitufe"
                    value={form.buttonText}
                    onChangeText={(v) => setField('buttonText', v)}
                  />
                  <Field
                    label="Kiungo (Play Store / tovuti)"
                    value={form.buttonUrl}
                    onChangeText={(v) => setField('buttonUrl', v)}
                    placeholder="https://..."
                  />
                </>
              ) : null}

              {form.type === 'ofa' ? (
                <View style={styles.ofaSection}>
                  {/* 1. Offer Mode: Discount vs Free */}
                  <Text style={styles.sectionHeading}>1. Aina ya Ofa</Text>
                  <View style={styles.kindRow}>
                    {OFFER_KINDS.map((k) => {
                      const active = form.offerKind === k.id;
                      return (
                        <TouchableOpacity
                          key={k.id}
                          style={[styles.kindCard, active && styles.kindCardActive]}
                          onPress={() => setField('offerKind', k.id)}
                          activeOpacity={0.85}>
                          <Icon name={k.icon} size={20} color={active ? '#a3e635' : '#94a3b8'} />
                          <Text style={[styles.kindTitle, active && { color: '#fff' }]}>{k.label}</Text>
                          <Text style={styles.kindSub}>{k.sub}</Text>
                        </TouchableOpacity>
                      );
                    })}
                  </View>

                  {/* 2. Pricing (Discount only) */}
                  {form.offerKind === 'discount' ? (
                    <>
                      <Text style={styles.sectionHeading}>2. Bei ya Kifurushi (TZS)</Text>
                      <View style={styles.twoCol}>
                        <View style={{ flex: 1 }}>
                          <Field
                            label="Bei ya kawaida"
                            value={form.offerOriginalAmountTsh}
                            onChangeText={(v) =>
                              setField('offerOriginalAmountTsh', v.replace(/\D/g, ''))
                            }
                            keyboardType="numeric"
                            placeholder="5000"
                          />
                        </View>
                        <View style={{ flex: 1 }}>
                          <Field
                            label="Bei ya Ofa *"
                            value={form.offerAmountTsh}
                            onChangeText={(v) => setField('offerAmountTsh', v.replace(/\D/g, ''))}
                            keyboardType="numeric"
                            placeholder="2500"
                          />
                        </View>
                      </View>
                      {discountPct > 0 ? (
                        <View style={styles.discountPreview}>
                          <Icon name="check-decagram" size={16} color="#a3e635" />
                          <Text style={styles.discountPreviewText}>
                            Badala ya {formatTsh(origVal)} → Lipa {formatTsh(offerVal)} (-{discountPct}%)
                          </Text>
                        </View>
                      ) : null}
                    </>
                  ) : null}

                  {/* 3. Access / Package Period */}
                  <Text style={styles.sectionHeading}>
                    {form.offerKind === 'free'
                      ? '2. Muda wa kutazama chaneli bure'
                      : '3. Muda wa kifurushi'}
                  </Text>
                  <View style={styles.chipRow}>
                    {ACCESS_DURATION_UNITS.map((u) => (
                      <Chip
                        key={u.id}
                        label={u.label}
                        active={form.offerDurationUnit === u.id}
                        onPress={() => setField('offerDurationUnit', u.id)}
                      />
                    ))}
                  </View>
                  {(() => {
                    const u =
                      ACCESS_DURATION_UNITS.find((x) => x.id === form.offerDurationUnit) ||
                      ACCESS_DURATION_UNITS[2];
                    return (
                      <View style={styles.unitInputRow}>
                        <TextInput
                          style={styles.unitInputBox}
                          value={form.offerDurationValue}
                          onChangeText={(v) => setField('offerDurationValue', v.replace(/\D/g, ''))}
                          keyboardType="numeric"
                          placeholder={u.placeholder}
                          placeholderTextColor="#64748b"
                        />
                        <View style={styles.unitTag}>
                          <Text style={styles.unitTagText}>{u.label}</Text>
                        </View>
                      </View>
                    );
                  })()}

                  {/* 4. Offer Stay Duration (Countdown) */}
                  <Text style={styles.sectionHeading}>
                    {form.offerKind === 'free'
                      ? '3. Ofa ikae hewani muda gani? (Countdown)'
                      : '4. Ofa ikae hewani muda gani? (Countdown)'}
                  </Text>
                  <View style={styles.chipRow}>
                    {STAY_UNITS.map((u) => (
                      <Chip
                        key={u.id}
                        label={u.label}
                        active={form.offerStayUnit === u.id}
                        onPress={() => setField('offerStayUnit', u.id)}
                      />
                    ))}
                  </View>
                  {(() => {
                    const u =
                      STAY_UNITS.find((x) => x.id === form.offerStayUnit) || STAY_UNITS[2];
                    return (
                      <View style={styles.unitInputRow}>
                        <TextInput
                          style={styles.unitInputBox}
                          value={form.offerStayValue}
                          onChangeText={(v) => setField('offerStayValue', v.replace(/\D/g, ''))}
                          keyboardType="numeric"
                          placeholder={u.placeholder}
                          placeholderTextColor="#64748b"
                        />
                        <View style={styles.unitTag}>
                          <Text style={styles.unitTagText}>{u.label}</Text>
                        </View>
                      </View>
                    );
                  })()}

                  {/* 5. Max Claims Quota */}
                  <Text style={styles.sectionHeading}>
                    {form.offerKind === 'free'
                      ? '4. Idadi ya watu wa kudaka (Nafasi)'
                      : '5. Idadi ya watu wa kudaka (Nafasi)'}
                  </Text>
                  <View style={styles.chipRow}>
                    <Chip
                      label="Weka kikomo"
                      active={!!form.hasQuotaLimit}
                      onPress={() =>
                        setForm((f) => ({
                          ...f,
                          hasQuotaLimit: true,
                          offerMaxClaims: f.offerMaxClaims || '200',
                        }))
                      }
                    />
                    <Chip
                      label="Bila kikomo"
                      active={!form.hasQuotaLimit}
                      onPress={() => setForm((f) => ({ ...f, hasQuotaLimit: false, offerMaxClaims: '' }))}
                    />
                  </View>
                  {form.hasQuotaLimit ? (
                    <View style={styles.unitInputRow}>
                      <TextInput
                        style={styles.unitInputBox}
                        value={form.offerMaxClaims}
                        onChangeText={(v) => setField('offerMaxClaims', v.replace(/\D/g, ''))}
                        keyboardType="numeric"
                        placeholder="mf. 200"
                        placeholderTextColor="#64748b"
                      />
                      <View style={styles.unitTag}>
                        <Text style={styles.unitTagText}>Watu</Text>
                      </View>
                    </View>
                  ) : null}

                  <Text style={styles.audienceNote}>
                    Inaonekana kwa wateja wa Bure na walioisha muda pekee. Ikifika 0 au muda kuisha inajifunga yenyewe.
                  </Text>
                </View>
              ) : (
                <>
                  <Text style={styles.label}>Kipaumbele</Text>
                  <View style={styles.chipRow}>
                    {[1, 2, 3, 4].map((p) => (
                      <Chip
                        key={p}
                        label={PRIORITY_LABELS[p]}
                        active={form.priority === p}
                        onPress={() => setField('priority', p)}
                      />
                    ))}
                  </View>

                  <Text style={styles.label}>Onyesha</Text>
                  <View style={styles.chipRow}>
                    {SHOW_MODES.map((m) => (
                      <Chip
                        key={m.id}
                        label={m.label}
                        active={form.showMode === m.id}
                        onPress={() => setField('showMode', m.id)}
                      />
                    ))}
                  </View>

                  <Text style={styles.label}>Lengo</Text>
                  <View style={styles.chipRow}>
                    {TARGETS.map((t) => (
                      <Chip
                        key={t.id}
                        label={t.label}
                        active={form.targetAudience === t.id}
                        onPress={() => setField('targetAudience', t.id)}
                      />
                    ))}
                  </View>
                </>
              )}

              <View style={styles.switchRow}>
                <Text style={styles.switchLabel}>Washa ofa mara moja</Text>
                <Switch
                  value={form.isActive}
                  onValueChange={(v) => setField('isActive', v)}
                  trackColor={{ true: '#a3e635' }}
                />
              </View>

              <View style={styles.modalActions}>
                <TouchableOpacity style={styles.cancelBtn} onPress={() => setModalOpen(false)}>
                  <Text style={styles.cancelText}>Ghairi</Text>
                </TouchableOpacity>
                <TouchableOpacity style={styles.saveBtn} onPress={handleSave} disabled={saving}>
                  {saving ? (
                    <ActivityIndicator color="#020617" />
                  ) : (
                    <Text style={styles.saveText}>Hifadhi</Text>
                  )}
                </TouchableOpacity>
              </View>
            </ScrollView>
          </View>
        </View>
      </Modal>

      <Modal visible={typePickerOpen} transparent animationType="fade">
        <TouchableOpacity
          style={styles.pickerBackdrop}
          activeOpacity={1}
          onPress={() => setTypePickerOpen(false)}>
          <View style={styles.pickerSheet}>
            <Text style={styles.pickerTitle}>Chagua aina</Text>
            {TYPES.map((t) => (
              <TouchableOpacity
                key={t.id}
                style={[styles.pickerRow, form.type === t.id && styles.pickerRowActive]}
                onPress={() => onTypeSelect(t.id)}>
                <Icon name={t.icon} size={22} color={t.color} />
                <Text style={styles.pickerRowText}>{t.label}</Text>
                {form.type === t.id ? <Icon name="check" size={20} color="#a3e635" /> : null}
              </TouchableOpacity>
            ))}
          </View>
        </TouchableOpacity>
      </Modal>
    </View>
  );
};

const StatCard = ({ label, value, icon, color }) => (
  <View style={styles.statCard}>
    <Icon name={icon} size={20} color={color} />
    <Text style={styles.statValue}>
      {typeof value === 'number' ? Number(value).toLocaleString() : value ?? '0'}
    </Text>
    <Text style={styles.statLabel}>{label}</Text>
  </View>
);

const Field = ({ label, value, onChangeText, multiline, placeholder, keyboardType }) => (
  <View style={styles.field}>
    <Text style={styles.fieldLabel}>{label}</Text>
    <TextInput
      style={[styles.input, multiline && styles.inputMulti]}
      value={value}
      onChangeText={onChangeText}
      placeholder={placeholder}
      placeholderTextColor="#64748b"
      multiline={multiline}
      keyboardType={keyboardType}
    />
  </View>
);

const Chip = ({ label, active, onPress }) => (
  <TouchableOpacity
    onPress={onPress}
    style={[styles.chip, active && styles.chipActive]}
    activeOpacity={0.8}>
    <Text style={[styles.chipText, active && styles.chipTextActive]}>{label}</Text>
  </TouchableOpacity>
);

const styles = StyleSheet.create({
  wrap: { flex: 1 },
  scroll: { padding: 16, paddingBottom: 40 },
  centered: { flex: 1, justifyContent: 'center', alignItems: 'center' },
  statsRow: { flexDirection: 'row', gap: 12, marginBottom: 12 },
  statCard: {
    flex: 1,
    backgroundColor: '#0f172a',
    borderRadius: 16,
    padding: 14,
    borderWidth: 1,
    borderColor: 'rgba(148, 163, 184, 0.12)',
  },
  statValue: { color: '#fff', fontSize: 22, fontWeight: '800', marginTop: 8 },
  statLabel: { color: '#94a3b8', fontSize: 12, marginTop: 4 },
  actionRow: { flexDirection: 'row', gap: 10, marginBottom: 20 },
  primaryBtn: {
    flexDirection: 'row',
    alignItems: 'center',
    justifyContent: 'center',
    gap: 8,
    backgroundColor: '#a3e635',
    borderRadius: 14,
    paddingVertical: 14,
    paddingHorizontal: 14,
  },
  primaryBtnText: { color: '#020617', fontWeight: '800', fontSize: 15 },
  secondaryBtn: {
    flexDirection: 'row',
    alignItems: 'center',
    justifyContent: 'center',
    gap: 7,
    backgroundColor: '#1e293b',
    borderRadius: 14,
    paddingVertical: 14,
    paddingHorizontal: 12,
    borderWidth: 1,
    borderColor: 'rgba(148, 163, 184, 0.16)',
  },
  secondaryBtnText: { color: '#e2e8f0', fontWeight: '700', fontSize: 14.5 },
  empty: { color: '#64748b', textAlign: 'center', marginTop: 24 },
  card: {
    backgroundColor: '#0f172a',
    borderRadius: 16,
    padding: 16,
    marginBottom: 12,
    borderWidth: 1,
    borderColor: 'rgba(148, 163, 184, 0.12)',
  },
  ofaCard: { borderColor: 'rgba(163, 230, 53, 0.25)' },
  badgeRow: { flexDirection: 'row', flexWrap: 'wrap', alignItems: 'center', gap: 6, marginBottom: 10 },
  typeBadge: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 5,
    paddingHorizontal: 9,
    paddingVertical: 4,
    borderRadius: 8,
  },
  typeBadgeText: { fontSize: 11, fontWeight: '800' },
  audiencePill: {
    backgroundColor: 'rgba(148, 163, 184, 0.12)',
    paddingHorizontal: 8,
    paddingVertical: 4,
    borderRadius: 8,
  },
  audiencePillText: { color: '#cbd5e1', fontSize: 10.5, fontWeight: '700' },
  closedPill: {
    backgroundColor: 'rgba(248, 113, 113, 0.16)',
    paddingHorizontal: 8,
    paddingVertical: 4,
    borderRadius: 8,
  },
  closedPillText: { color: '#f87171', fontSize: 10.5, fontWeight: '800' },
  cardTop: { flexDirection: 'row', alignItems: 'flex-start' },
  cardTitle: { color: '#fff', fontSize: 16.5, fontWeight: '800' },
  cardDesc: { color: '#94a3b8', fontSize: 12.5, marginTop: 4 },
  cardStats: { color: '#64748b', fontSize: 11, marginTop: 10 },
  offerSummaryBox: {
    marginTop: 10,
    backgroundColor: '#020617',
    borderRadius: 12,
    padding: 11,
    borderWidth: 1,
    borderColor: 'rgba(148, 163, 184, 0.1)',
  },
  offerLine: { color: '#a3e635', fontSize: 13.5, fontWeight: '800' },
  offerFreeLine: { color: '#34d399', fontSize: 13.5, fontWeight: '800' },
  strikeText: { color: '#94a3b8', textDecorationLine: 'line-through', fontWeight: '600' },
  offerMetaLine: { color: '#cbd5e1', fontSize: 11.5, marginTop: 5 },
  quotaWrap: { marginTop: 8 },
  quotaHeader: { flexDirection: 'row', justifyContent: 'space-between', marginBottom: 4 },
  quotaText: { color: '#cbd5e1', fontSize: 11.5, fontWeight: '700' },
  quotaRem: { color: '#a3e635', fontSize: 11.5, fontWeight: '800' },
  progressBg: { height: 6, backgroundColor: '#1e293b', borderRadius: 99, overflow: 'hidden' },
  progressFill: { height: 6, backgroundColor: '#a3e635', borderRadius: 99 },
  cardActions: { flexDirection: 'row', justifyContent: 'flex-end', marginTop: 8, gap: 8 },
  iconBtn: { padding: 8 },
  modalBackdrop: {
    flex: 1,
    backgroundColor: 'rgba(2, 6, 23, 0.82)',
    justifyContent: 'flex-end',
  },
  modalSheet: {
    backgroundColor: '#0f172a',
    borderTopLeftRadius: 24,
    borderTopRightRadius: 24,
    maxHeight: '92%',
    padding: 20,
    borderTopWidth: 1,
    borderColor: 'rgba(148, 163, 184, 0.14)',
  },
  modalHeader: {
    flexDirection: 'row',
    alignItems: 'center',
    justifyContent: 'space-between',
    marginBottom: 14,
  },
  modalTitle: { color: '#fff', fontSize: 21, fontWeight: '800' },
  closeModalBtn: {
    width: 34,
    height: 34,
    borderRadius: 17,
    backgroundColor: '#1e293b',
    alignItems: 'center',
    justifyContent: 'center',
  },
  label: { color: '#94a3b8', fontSize: 12.5, fontWeight: '700', marginTop: 10, marginBottom: 6 },
  sectionHeading: {
    color: '#e2e8f0',
    fontSize: 13,
    fontWeight: '800',
    marginTop: 12,
    marginBottom: 8,
  },
  typeSelect: {
    flexDirection: 'row',
    alignItems: 'center',
    backgroundColor: '#020617',
    borderRadius: 12,
    borderWidth: 1,
    borderColor: '#1e293b',
    padding: 11,
    marginBottom: 12,
    gap: 10,
  },
  typeSelectIcon: {
    width: 36,
    height: 36,
    borderRadius: 10,
    alignItems: 'center',
    justifyContent: 'center',
  },
  typeSelectLabel: { flex: 1, color: '#fff', fontSize: 15, fontWeight: '700' },
  chipRow: { flexDirection: 'row', flexWrap: 'wrap', gap: 8, marginBottom: 10 },
  chip: {
    paddingHorizontal: 12,
    paddingVertical: 8,
    borderRadius: 999,
    backgroundColor: '#1e293b',
  },
  chipActive: { backgroundColor: '#a3e635' },
  chipText: { color: '#cbd5e1', fontSize: 12, fontWeight: '700' },
  chipTextActive: { color: '#020617' },
  field: { marginBottom: 10 },
  fieldLabel: { color: '#94a3b8', fontSize: 12, fontWeight: '600', marginBottom: 5 },
  input: {
    backgroundColor: '#020617',
    borderRadius: 12,
    borderWidth: 1,
    borderColor: '#1e293b',
    color: '#fff',
    paddingHorizontal: 12,
    paddingVertical: 10,
    fontSize: 15,
  },
  inputMulti: { minHeight: 64, textAlignVertical: 'top' },
  ofaSection: {
    backgroundColor: '#0b1220',
    borderRadius: 16,
    padding: 14,
    marginTop: 4,
    marginBottom: 12,
    borderWidth: 1,
    borderColor: 'rgba(148, 163, 184, 0.12)',
  },
  kindRow: { flexDirection: 'row', gap: 10, marginBottom: 6 },
  kindCard: {
    flex: 1,
    backgroundColor: '#020617',
    borderRadius: 14,
    padding: 12,
    borderWidth: 1.5,
    borderColor: '#1e293b',
  },
  kindCardActive: {
    borderColor: '#a3e635',
    backgroundColor: 'rgba(163, 230, 53, 0.08)',
  },
  kindTitle: { color: '#cbd5e1', fontSize: 14, fontWeight: '800', marginTop: 6 },
  kindSub: { color: '#94a3b8', fontSize: 11, marginTop: 3, lineHeight: 15 },
  twoCol: { flexDirection: 'row', gap: 10 },
  discountPreview: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 8,
    backgroundColor: 'rgba(163, 230, 53, 0.12)',
    borderRadius: 10,
    paddingHorizontal: 10,
    paddingVertical: 8,
    marginBottom: 6,
  },
  discountPreviewText: { color: '#a3e635', fontSize: 12, fontWeight: '700', flex: 1 },
  unitInputRow: {
    flexDirection: 'row',
    alignItems: 'center',
    backgroundColor: '#020617',
    borderRadius: 12,
    borderWidth: 1,
    borderColor: '#334155',
    overflow: 'hidden',
    marginBottom: 8,
  },
  unitInputBox: {
    flex: 1,
    color: '#fff',
    paddingHorizontal: 14,
    paddingVertical: 11,
    fontSize: 16,
    fontWeight: '800',
  },
  unitTag: {
    backgroundColor: '#1e293b',
    paddingHorizontal: 14,
    paddingVertical: 12,
    borderLeftWidth: 1,
    borderColor: '#334155',
  },
  unitTagText: {
    color: '#a3e635',
    fontSize: 13,
    fontWeight: '800',
  },
  audienceNote: {
    color: '#64748b',
    fontSize: 11.5,
    lineHeight: 16,
    marginTop: 4,
  },
  switchRow: {
    flexDirection: 'row',
    justifyContent: 'space-between',
    alignItems: 'center',
    marginVertical: 10,
  },
  switchLabel: { color: '#fff', fontSize: 15, fontWeight: '700' },
  modalActions: { flexDirection: 'row', gap: 12, marginTop: 12, marginBottom: 24 },
  cancelBtn: {
    flex: 1,
    paddingVertical: 14,
    borderRadius: 12,
    backgroundColor: '#1e293b',
    alignItems: 'center',
  },
  cancelText: { color: '#cbd5e1', fontWeight: '700' },
  saveBtn: {
    flex: 1.2,
    paddingVertical: 14,
    borderRadius: 12,
    backgroundColor: '#a3e635',
    alignItems: 'center',
  },
  saveText: { color: '#020617', fontWeight: '800', fontSize: 15 },
  pickerBackdrop: {
    flex: 1,
    backgroundColor: 'rgba(0,0,0,0.65)',
    justifyContent: 'center',
    padding: 24,
  },
  pickerSheet: {
    backgroundColor: '#0f172a',
    borderRadius: 16,
    padding: 16,
    borderWidth: 1,
    borderColor: '#1e293b',
  },
  pickerTitle: { color: '#fff', fontSize: 17, fontWeight: '800', marginBottom: 10 },
  pickerRow: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 12,
    paddingVertical: 13,
    paddingHorizontal: 8,
    borderRadius: 10,
  },
  pickerRowActive: { backgroundColor: '#1e293b' },
  pickerRowText: { flex: 1, color: '#fff', fontSize: 15, fontWeight: '600' },
});

export default PromotionSection;
