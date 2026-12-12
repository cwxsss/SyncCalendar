import { i18n } from '@kit.LocalizationKit';

export class ContactSearch {
  private static converter: i18n.Transliterator | undefined = undefined;

  static spelling(name: string): string {
    if (!/[\u3400-\u9fff]/.test(name)) { return name.toLowerCase(); }
    try {
      if (!ContactSearch.converter) {
        ContactSearch.converter = i18n.Transliterator.getInstance('Han-Latin');
      }
      const syllables = ContactSearch.converter.transform(name).toLowerCase().normalize('NFD')
        .replace(/[\u0300-\u036f]/g, '').split(/[^a-z0-9]+/).filter((v: string) => v.length > 0);
      return syllables.join('') + ' ' + syllables.map((v: string) => v.charAt(0)).join('');
    } catch (_) { return name; }
  }
}
