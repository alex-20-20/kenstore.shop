const SUPA_URL='https://gnophtajdfjnnuqgengd.supabase.co';
const SUPA_KEY='eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6Imdub3BodGFqZGZqbm51cWdlbmdkIiwicm9sZSI6ImFub24iLCJpYXQiOjE3OTUwOTczODEsImV4cCI6MjExMDY3MzM4MX0.xBfTtENJdK7ck-KRMFl75mm2-DE0YqtaH3BvQmkF9AM';
function kenClient(admin = false) {
  return window.supabase?.createClient(SUPA_URL, SUPA_KEY, {
    auth: { storageKey: admin ? 'ks-admin-auth' : 'ks-shop-auth' }
  });
}
async function kenResult(request) {
  const { data, error } = await request;
  if (error) throw error;
  return data;
}
function kenReadCatalog(client) {
  return kenResult(client.from('store_catalog').select('products,categories,subcategories,site,updated_at').eq('id', 1).maybeSingle());
}
function kenReadPublicMaintenance(client) {
  return kenResult(client.rpc('ken_public_maintenance_status'));
}

if (typeof module !== 'undefined') module.exports = { SUPA_URL, SUPA_KEY };

function cardBenefit(product){
  if(typeof product.cardBenefit==='string'&&product.cardBenefit.trim())return product.cardBenefit.trim();
  const tags=Array.isArray(product.pills)?product.pills.map(tag=>String(tag).trim()).filter(Boolean):[];
  const redundant=[product.n,product.t].map(value=>String(value||'').toLowerCase());
  const useful=tags.filter(tag=>tag.length<=18&&!redundant.some(text=>text.includes(tag.toLowerCase()))
    && !/^(?:gratis|entrega inmediata|\d+\s*(?:días?|mes(?:es)?|años?))$/iu.test(tag));
  return useful.find(tag=>/\b4K\b/i.test(tag))||useful[0]||'';
}

// La tienda y el panel presentan las mismas variantes sin fusionar sus registros.
function storePlans(product){
  return Array.isArray(product.plans)?product.plans:[];
}
function cardType(product){
  const type=String(product.t||'').trim();
  if(/\bapk\b/i.test(product.n)||productSubcategories(product).some(s=>/^apk$/i.test(s)))return 'APK';
  return type;
}
function catalogDuration(product){
  return accessDurationLabel(product.accessDuration)||
    String(product.i||product.d||'').match(/\bduraci[oó]n\s*:\s*(\d+\s*(?:d[ií]as?|mes(?:es)?|a[nñ]os?))/iu)?.[1]||'';
}
function catalogFamily(product){
  // Solo unir variantes conocidas de la misma modalidad y categoría.
  if(storePlans(product).length||product.c==='Regalos')return null;
  const name=product.n.trim();
  if(/^Prime Video(?: \d+ (?:días?|mes(?:es)?|años?))?$/iu.test(name))return 'Prime Video';
  if(/^Crunchyroll(?: Premium)?(?: \d+ (?:días?|mes(?:es)?|años?))?$/iu.test(name))return 'Crunchyroll';
  if(/^Muse IA · \d+ (?:billón|billones) de tokens$/iu.test(name))return 'Muse IA';
  if(/^McAfee Plus · (?:\d+ años?|permanente)$/iu.test(name))return 'McAfee Plus';
  if(/^Free Fire [\d,]+ \+ \d+ Diamantes$/iu.test(name))return 'Free Fire · Diamantes';
  if(/^Free Fire Tarjeta (?:Semanal(?: Básica)?|Mensual)$/iu.test(name))return 'Free Fire · Tarjetas';
  return null;
}
function familyOptionLabel(product){
  const name=product.n.trim();
  if(/^Free Fire /i.test(name))return name.replace(/^Free Fire (?:Tarjeta )?/i,'');
  return catalogDuration(product)||name.split(' · ').pop();
}
function catalogGroupKey(product,family){
  return family?JSON.stringify([family,product.c,product.t,cardType(product)]):product.id;
}
