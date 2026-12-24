@EndUserText.label: 'Edit Shopify order - item'
define abstract entity ZA_SHOPIFY_EDIT_ITEM
{
  Sku      : abap.char(50);
  Quantity : abap.int4;          // new total quantity, 0 = remove
  Price    : abap.dec(15,2);     // optional -> ZSEL on a NEW SO item (0 / missing = SAP pricing)
  Discount : abap.dec(15,2);     // optional -> ZDIS on a NEW SO item (0 / missing = none)
  _Order   : association to parent ZA_SHOPIFY_EDIT_ORDER;
}
