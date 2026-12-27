import { useEffect, useState } from 'react';
import { Building2, Check } from 'lucide-react';
import { useLanguage } from '@/i18n/LanguageContext';
import { findSociety, type LoginSociety } from '@/lib/societiesLogin';

interface Props {
  value: LoginSociety | null;
  onChange: (society: LoginSociety | null) => void;
}

/** Finds the society by its name or login code. There is no full list to browse before login. */
const SocietyFinder = ({ value, onChange }: Props) => {
  const { t } = useLanguage();
  const [query, setQuery] = useState('');
  const [matches, setMatches] = useState<LoginSociety[]>([]);
  const [state, setState] = useState<'idle' | 'searching' | 'done' | 'failed'>('idle');
  const typed = query.trim();

  useEffect(() => {
    setMatches([]);
    if (typed.length < 3) {
      setState('idle');
      return;
    }
    let cancelled = false;
    setState('searching');
    const timer = setTimeout(async () => {
      try {
        const rows = await findSociety(typed);
        if (cancelled) return;
        setMatches(rows);
        setState('done');
      } catch (e) {
        console.error('[findSociety]', e);
        if (!cancelled) setState('failed');
      }
    }, 400);
    return () => {
      cancelled = true;
      clearTimeout(timer);
    };
  }, [typed]);

  const label = 'text-xs font-medium text-muted-foreground uppercase tracking-wider';

  if (value) {
    return (
      <div className="mb-3 flex flex-col gap-2">
        <span className={label}>{t('login.societyLabel')}</span>
        <div className="flex items-center gap-2 rounded-xl border border-primary/30 bg-primary/5 px-3 py-2.5">
          <Check className="h-4 w-4 shrink-0 text-primary" aria-hidden />
          <span className="min-w-0 flex-1 truncate text-sm font-medium">{value.name}</span>
          <button
            type="button"
            className="shrink-0 text-xs text-primary underline"
            onClick={() => {
              setQuery('');
              onChange(null);
            }}
          >
            {t('login.changeSociety')}
          </button>
        </div>
      </div>
    );
  }

  return (
    <div className="mb-3 flex flex-col gap-2">
      <label htmlFor="society-search" className={label}>
        {t('login.societyLabel')}
      </label>
      <div className="relative">
        <Building2 className="pointer-events-none absolute left-3 top-1/2 h-4 w-4 -translate-y-1/2 text-muted-foreground" />
        <input
          id="society-search"
          className="input-field pl-10 w-full"
          placeholder={t('login.societySearchPlaceholder')}
          autoComplete="off"
          value={query}
          onChange={(e) => setQuery(e.target.value)}
        />
      </div>
      {matches.map((s) => (
        <button
          key={s.id}
          type="button"
          className="rounded-xl border border-border px-3 py-2.5 text-left text-sm font-medium hover:bg-muted transition-colors"
          onClick={() => onChange(s)}
        >
          {s.name}
          {s.city && <span className="block text-xs font-normal text-muted-foreground">{s.city}</span>}
        </button>
      ))}
      <p className={`text-xs ${state === 'failed' ? 'text-destructive' : 'text-muted-foreground'}`} aria-live="polite">
        {state === 'searching' && t('app.loading')}
        {state === 'failed' && t('login.connectionProblem')}
        {state === 'done' && (matches.length ? t('login.societyPickMatch') : t('login.societyNoMatch'))}
        {state === 'idle' && t('login.societySearchHint')}
      </p>
    </div>
  );
};

export default SocietyFinder;
