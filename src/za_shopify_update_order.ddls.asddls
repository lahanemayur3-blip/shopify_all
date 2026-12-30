@EndUserText.label: 'Update Shopify order - action parameter'
define abstract entity ZA_SHOPIFY_UPDATE_ORDER
{
  // Empty or left out = keep the value in the table and in SAP
  ShopifyOrderId      : abap.char(20);    // with or without leading zeros
  UpdatedDate         : abap.char(10);    // Shopify updated_at, only shown in the message
  UpdatedTime         : abap.char(8);
  CustomerEmail       : abap.char(255);   // sold-to + bill-to e-mail
  CustomerPhone       : abap.char(20);    // sold-to phone if CustDefPhone is empty
  CustDefName         : abap.char(100);   // sold-to (SP)
  CustDefAddress1     : abap.char(255);
  CustDefCity         : abap.char(60);
  CustDefZip          : abap.char(10);
  CustDefPhone        : abap.char(20);
  CustDefProvinceCode : abap.char(3);
  CustDefCountryCode  : abap.char(2);
  BillingName         : abap.char(100);   // bill-to (BP)
  BillingAddress1     : abap.char(255);
  BillingCity         : abap.char(60);
  BillingZip          : abap.char(10);
  BillingPhone        : abap.char(20);
  BillingProvinceCode : abap.char(3);
  BillingCountryCode  : abap.char(2);
}
