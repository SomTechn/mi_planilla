(() => {
  const ROL = new URLSearchParams(location.search).get('rol') || 'supervisor';
  const F = '2026-12-18';
  const Z = (f, h) => new Date(`${f}T${h}:00-06:00`).toISOString();
  const E = [
    { id: 'e0', nombre: 'Daniela Patricia Suazo Lara', color: '#7C3AED' },
    { id: 'e1', nombre: 'María José Castro Flores', color: '#DB2777' },
    { id: 'e2', nombre: 'Carlos Andrés Mejía Rivera', color: '#2563EB' },
    { id: 'e3', nombre: 'Luis Fernando Díaz Ortega', color: '#059669' },
    { id: 'e4', nombre: 'Sofía Alejandra Reyes Pineda', color: '#D97706' },
  ].map(e => ({ ...e, activo: true, recibe_salario: true, tipo_vinculo: 'empleado', cargo: 'Gestor', user_id: e.id === 'e0' ? 'u0' : e.id === 'e2' ? 'u2' : null }));
  let n = 0;
  const M = (emp, f, tipo, h, x = {}) => ({ id: 'm' + (++n), empresa_id: 'x', empleado_id: emp, fecha: f, tipo, marcado_en: Z(f, h), estado: 'aprobado', origen: 'empleado', alertas: [], anulado: false, foto_path: `${emp}/${n}.jpg`, precision_m: 12, lat: 15.5, lng: -88.0, auto_aprobado: true, ...x });
  const fz = { alertas: ['fuera_zona'], distancia_m: 840, auto_aprobado: false };
  const marcajes = [
    M('e1', F, 'entrada', '08:06', { origen: 'solicitud', foto_path: null, alertas: ['olvido'], motivo_edicion: 'Se me olvidó marcar' }), M('e1', F, 'salida', '17:37', fz),
    M('e2', F, 'entrada', '08:00', fz), M('e2', F, 'almuerzo_inicio', '13:07', fz), M('e2', F, 'almuerzo_fin', '14:01', { origen: 'admin', foto_path: null, motivo_edicion: 'Olvidó marcar el regreso' }),
    M('e2', F, 'salida', '17:02', { ...fz, hora_original: Z(F, '17:48'), motivo_edicion: 'Salió a las 5:02, marcó tarde desde la casa' }),
    M('e3', F, 'entrada', '07:55'), M('e3', F, 'almuerzo_inicio', '12:00'), M('e3', F, 'almuerzo_fin', '13:00'), M('e3', F, 'salida', '17:05'),
    M('e4', F, 'entrada', '08:12', { estado: 'pendiente', ...fz, auto_aprobado: false }),
    M('e0', F, 'entrada', '08:06', { estado: 'pendiente', ...fz }),
    // días anteriores de Carlos
    M('e2', '2026-12-17', 'entrada', '07:58'), M('e2', '2026-12-17', 'almuerzo_inicio', '12:10'), M('e2', '2026-12-17', 'almuerzo_fin', '13:05'), M('e2', '2026-12-17', 'salida', '17:00'),
    M('e2', '2026-12-17', 'salida', '16:20', { anulado: true, estado: 'rechazado', motivo_anulacion: 'La foto no se ve bien; vuelve a marcar' }),
    M('e2', '2026-12-16', 'entrada', '08:03'), M('e2', '2026-12-16', 'salida', '17:10'),
  ];
  const resumen = E.map(e => { const mm = marcajes.filter(m => m.empleado_id === e.id && m.fecha === F && !m.anulado); const en = mm.find(m => m.tipo === 'entrada'), sa = mm.find(m => m.tipo === 'salida');
    return { empleado_id: e.id, fecha: F, libre: false, sin_horario: true, n_marcas: mm.length, n_pendientes: mm.filter(m => m.estado === 'pendiente').length, tarde_min: 0, extra_min: 0, falta: false,
      trabajado_min: en && sa ? Math.round((new Date(sa.marcado_en) - new Date(en.marcado_en)) / 60000) - 60 : null }; });
  const yo = ROL === 'empleado' ? E[2] : E[0];
  const T = {
    pl_parametros: [{ clave: 'marcaje_habilitado', valor: 'si' }, { clave: 'empresa_nombre', valor: 'Empresa Demo' }],
    pl_empleados: E, pl_marcajes: marcajes, pl_marcaje_intentos: [], pl_horas_extra: [],
    pl_periodos: [{ id: 'p1', nombre: 'Salario del 16 al 31 de diciembre 2026', estado: 'abierta', fecha_inicio: '2026-12-16', fecha_fin: '2026-12-31', codigo: 'S-202612-2' }],
  };
  const R = {
    pl_acceso: { autorizado: true }, pl_es_admin: false, pl_es_supervisor: ROL === 'supervisor', pl_mi_suscripcion: null, pl_mi_horario: null,
    pl_lista_empleados: E, pl_marcaje_resumen: resumen,
    pl_alertas_marcaje: { marcajes: marcajes.filter(m => m.fecha === F && m.estado === 'pendiente' && m.alertas.length).map(m => ({ ...m, nombre: E.find(e => e.id === m.empleado_id).nombre })), sin_entrada: [], sin_salida: [] },
  };
  const filtra = (rows, fs) => rows.filter(r => fs.every(([op, k, v]) => !(k in r) || (op === 'eq' ? r[k] === v : op === 'neq' ? r[k] !== v : op === 'gte' ? r[k] >= v : op === 'lte' ? r[k] <= v : op === 'in' ? v.includes(r[k]) : true)));
  function B(tabla) {
    const st = { fs: [], one: null, head: false, write: false };
    const b = {
      select(_, o) { if (o && o.head) st.head = true; return b; },
      eq(k, v) { st.fs.push(['eq', k, v]); return b; }, neq(k, v) { st.fs.push(['neq', k, v]); return b; },
      gte(k, v) { st.fs.push(['gte', k, v]); return b; }, lte(k, v) { st.fs.push(['lte', k, v]); return b; }, in(k, v) { st.fs.push(['in', k, v]); return b; },
      order() { return b; }, limit() { return b; }, is() { return b; }, not() { return b; }, or() { return b; }, range() { return b; }, filter() { return b; }, match() { return b; },
      maybeSingle() { st.one = 'm'; return b; }, single() { st.one = 's'; return b; },
      insert() { st.write = true; return b; }, update() { st.write = true; return b; }, upsert() { st.write = true; return b; }, delete() { st.write = true; return b; },
      then(ok, ko) {
        let data = st.write ? null : filtra(T[tabla] || [], st.fs);
        if (tabla === 'pl_empleados' && st.fs.some(f => f[1] === 'user_id')) data = [yo];
        if (st.one) data = data ? data[0] || null : null;
        return Promise.resolve({ data, error: null, count: 0 }).then(ok, ko);
      },
    };
    return b;
  }
  const av = p => { const e = E.find(x => p.startsWith(x.id)) || E[0]; const ini = e.nombre.split(' ').map(w => w[0]).slice(0, 2).join('');
    return 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(`<svg xmlns="http://www.w3.org/2000/svg" width="200" height="200"><rect width="200" height="200" fill="${e.color}"/><circle cx="100" cy="80" r="38" fill="rgba(255,255,255,.85)"/><rect x="40" y="128" width="120" height="80" rx="40" fill="rgba(255,255,255,.85)"/><text x="100" y="92" text-anchor="middle" font-family="Arial" font-size="30" font-weight="700" fill="${e.color}">${ini}</text></svg>`); };
  const client = {
    auth: { getSession: async () => ({ data: { session: { user: { id: yo.user_id, email: 'demo@planilla.maspisto.hn' } } } }), getUser: async () => ({ data: { user: { id: yo.user_id } } }),
      onAuthStateChange: () => ({ data: { subscription: { unsubscribe() { } } } }), signOut: async () => ({}) },
    from: B, rpc: (nm) => ({ then(ok, ko) { return Promise.resolve({ data: nm in R ? R[nm] : null, error: null }).then(ok, ko); } }),
    storage: { from: () => ({ createSignedUrls: async ps => ({ data: ps.map(p => ({ path: p, signedUrl: av(p) })) }), createSignedUrl: async p => ({ data: { signedUrl: av(p) } }), upload: async () => ({ data: {} }) }) },
    channel: () => { const c = { on: () => c, subscribe: () => c }; return c; }, removeChannel() { }, functions: { invoke: async () => ({ data: null }) },
  };
  window.supabase = { createClient: () => client };
})();
