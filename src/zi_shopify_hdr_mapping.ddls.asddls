@AccessControl.authorizationCheck: #NOT_REQUIRED
@EndUserText.label: 'Shopify order header with SAP mapping'
@Metadata.ignorePropagatedAnnotations: true
define root view entity ZI_SHOPIFY_HDR_MAPPING
  // One header row = the first line of each order message (no GROUP BY needed here)
  as select from ZI_SHOPIFY_ORD_HDR_GRP as grp
    inner join   zshopify_order         as shop on  shop.id           = grp.ShopifyOrderId
                                                and shop.method       = grp.Method
                                                and shop.updated_date = grp.UpdatedDate
                                                and shop.updated_time = grp.UpdatedTime
                                                and shop.line_item_id = grp.FirstLineItemId

  // Parent -> child
  composition [0..*] of ZI_SHOPIFY_ITEM_MAPPING as _Item

  // Mapping tables as [0..1] associations (each must hit at most ONE row)
  association [0..1] to zdb_slsarea_map as _SlsArea on  _SlsArea.channel = 'SHOPIFY'

  association [0..1] to zdb_cust_map    as _CustMap on  _CustMap.company_code  = '1000'
                                                    and _CustMap.sales_org     = '1000'
                                                    and _CustMap.channel       = 'SHOPIFY'
                                                    and _CustMap.customer_code = shop.final_status

  // NOTE: your table holds 'CreateOrder'; this literal must match what zdb_ordtype_map.method contains
  association [0..1] to zdb_ordtype_map as _OrdType on  _OrdType.channel = 'SHOPIFY'
                                                    and _OrdType.method  = 'Create Order'

  // Return order type: same mapping table, row with method 'Return Order' (e.g. CBAR)
  association [0..1] to zdb_ordtype_map as _RetType on  _RetType.channel = 'SHOPIFY'
                                                    and _RetType.method  = 'Return Order'
                                                    
    association [0..1] to ZI_SHOPIFY_SO_REF as _SoRef on _SoRef.ShopifyOrderId = shop.id 

                                                  
{
  key grp.ShopifyOrderId,
  key grp.Method,
  key grp.UpdatedDate,
  key grp.UpdatedTime,
      shop.created_at              as CreatedAt,
      shop.cancel_reason           as CancelReason,
      shop.cancelled_at            as CancelledAt,
      shop.confirmation_number     as ConfirmationNumber,
      shop.current_total_price     as CurrentTotalPrice,
      shop.current_subtotal_price  as CurrentSubtotalPrice,
      shop.current_total_discounts as CurrentTotalDiscounts,
      shop.current_total_tax       as CurrentTotalTax,
      shop.order_number            as OrderNumber,
      shop.tags                    as Tags,
      shop.tax_line_title          as TaxLineTitle,
      shop.total_line_items_price  as TotalLineItemsPrice,
      shop.total_shipping_amount   as TotalShippingAmount,
      shop.billing_address1        as BillingAddress1,
      shop.billing_phone           as BillingPhone,
      shop.billing_city            as BillingCity,
      shop.billing_zip             as BillingZip,
      shop.billing_name            as BillingName,
      shop.billing_country_code    as BillingCountryCode,
      shop.billing_province_code   as BillingProvinceCode,
      shop.customer_email          as CustomerEmail,
      shop.customer_phone          as CustomerPhone,
      shop.cust_def_address1       as CustDefAddress1,
      shop.cust_def_city           as CustDefCity,
      shop.cust_def_zip            as CustDefZip,
      shop.cust_def_phone          as CustDefPhone,
      shop.cust_def_name           as CustDefName,
      shop.cust_def_province_code  as CustDefProvinceCode,
      shop.cust_def_country_code   as CustDefCountryCode,
      shop.shipping_address1       as ShippingAddress1,
      shop.shipping_phone          as ShippingPhone,
      shop.shipping_city           as ShippingCity,
      shop.shipping_zip            as ShippingZip,
      shop.shipping_name           as ShippingName,
      shop.shipping_country_code   as ShippingCountryCode,
      shop.shipping_province_code  as ShippingProvinceCode,
      shop.final_status            as FinalStatus,
      shop.sales_order             as SalesOrder,
      shop.so_status               as SoStatus,
      shop.so_message              as SoMessage,

      // Derived SAP values
      _SlsArea.sales_org        as SalesOrganization,
      _SlsArea.distr_channel    as DistributionChannel,
      _SlsArea.division         as Division,
      _CustMap.sap_customer     as SoldToParty,
      _OrdType.sales_order_type as SalesOrderType,
      _RetType.sales_order_type as ReturnOrderType,

      /* Associations */
      _Item,
      _SoRef.SalesOrder as BaseSalesOrder
}
