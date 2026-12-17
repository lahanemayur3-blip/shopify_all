" Global class ZBP_I_SHOPIFY_HDR_MAPPING: ABSTRACT FINAL FOR BEHAVIOR OF zi_shopify_hdr_mapping
" Paste into the class's "Local Types" tab.
"
" Flow:
"  1. Action createSalesOrder: checks mappings, calls ZCL_SHOPIFY_SO_API (API_SALES_ORDER_SRV deep insert).
"     The API creates and commits the SO in its own session and returns the number right away.
"  2. The action stores SalesOrder / SoStatus ('S' or 'E') / SoMessage in the transactional buffer.
"  3. Saver save_modified writes them to ALL lines of that order message in zshopify_order.

CLASS lhc_shopifyorder DEFINITION INHERITING FROM cl_abap_behavior_handler.
  PRIVATE SECTION.
    METHODS get_global_authorizations FOR GLOBAL AUTHORIZATION
      IMPORTING REQUEST requested_authorizations FOR ShopifyOrder RESULT result.

    METHODS lock FOR LOCK
      IMPORTING keys FOR LOCK ShopifyOrder.

    METHODS get_instance_features FOR INSTANCE FEATURES
      IMPORTING keys REQUEST requested_features FOR ShopifyOrder RESULT result.

    METHODS createSalesOrder FOR MODIFY
      IMPORTING keys FOR ACTION ShopifyOrder~createSalesOrder RESULT result.
ENDCLASS.

CLASS lhc_shopifyorder IMPLEMENTATION.

  METHOD get_global_authorizations.
    " TODO: replace with AUTHORITY-CHECK on your own IAM authorization object
    IF requested_authorizations-%update = if_abap_behv=>mk-on.
      result-%update = if_abap_behv=>auth-allowed.
    ENDIF.
    IF requested_authorizations-%action-createSalesOrder = if_abap_behv=>mk-on.
      result-%action-createSalesOrder = if_abap_behv=>auth-allowed.
    ENDIF.
  ENDMETHOD.

  METHOD lock.
    " Optional: custom lock object via cl_abap_lock_object_factory to stop two users
    " pressing the button at the same moment. Feature control blocks a second run once SO exists.
  ENDMETHOD.

  METHOD get_instance_features.
    READ ENTITIES OF zi_shopify_hdr_mapping IN LOCAL MODE
      ENTITY ShopifyOrder
        FIELDS ( Method SalesOrder SoStatus ) WITH CORRESPONDING #( keys )
      RESULT DATA(orders)
      FAILED failed.

    result = VALUE #( FOR o IN orders
                      ( %tky                     = o-%tky
                        %action-createSalesOrder = COND #( WHEN o-Method = 'CreateOrder'
                                                             AND o-SalesOrder IS INITIAL
                                                             AND o-SoStatus  <> 'S'
                                                           THEN if_abap_behv=>fc-o-enabled
                                                           ELSE if_abap_behv=>fc-o-disabled ) ) ).
  ENDMETHOD.

  METHOD createSalesOrder.
    READ ENTITIES OF zi_shopify_hdr_mapping IN LOCAL MODE
      ENTITY ShopifyOrder
        ALL FIELDS WITH CORRESPONDING #( keys )
        RESULT DATA(orders)
      ENTITY ShopifyOrder BY \_Item
        ALL FIELDS WITH CORRESPONDING #( keys )
        RESULT DATA(items).

    DATA order_items LIKE items.
    DATA lv_so       TYPE string.
    DATA lv_error    TYPE string.

    LOOP AT orders INTO DATA(order).
      CLEAR: order_items, lv_so, lv_error.

      order_items = VALUE #( FOR i IN items
                             WHERE ( ShopifyOrderId = order-ShopifyOrderId AND Method = order-Method
                                 AND UpdatedDate    = order-UpdatedDate    AND UpdatedTime = order-UpdatedTime )
                             ( i ) ).

      " ---- 1. Pre-checks ------------------------------------------------------------
      IF order-Method <> 'CreateOrder'.
        lv_error = |Method { order-Method } does not create a sales order|.
      ELSEIF order-SalesOrder IS NOT INITIAL.
        lv_error = |Sales order { order-SalesOrder } already exists|.
      ELSEIF order-SalesOrderType IS INITIAL OR order-SalesOrganization IS INITIAL
          OR order-DistributionChannel IS INITIAL OR order-Division IS INITIAL.
        lv_error = `Order type / sales area mapping missing for channel SHOPIFY`.
      ELSEIF order-SoldToParty IS INITIAL.
        lv_error = |No SAP customer mapped for { order-FinalStatus }|.
      ELSEIF order_items IS INITIAL.
        lv_error = `Order has no line items`.
      ELSE.
        LOOP AT order_items INTO DATA(chk) WHERE Product IS INITIAL OR Plant IS INITIAL.
          lv_error = |Material or plant mapping missing for SKU { chk-Sku } / location { chk-LocationId }|.
          EXIT.
        ENDLOOP.
      ENDIF.

      " ---- 2. Create the sales order through API_SALES_ORDER_SRV -------------------------
      IF lv_error IS INITIAL.
        NEW zcl_shopify_so_api( )->create_sales_order(
          EXPORTING is_order       = CORRESPONDING #( order )
                    it_items       = CORRESPONDING #( order_items )
          IMPORTING ev_sales_order = lv_so
                    ev_error       = lv_error ).
      ENDIF.

      " ---- 3. Store the result (written to zshopify_order by the saver) ----------------
      MODIFY ENTITIES OF zi_shopify_hdr_mapping IN LOCAL MODE
        ENTITY ShopifyOrder
          UPDATE FIELDS ( SalesOrder SoStatus SoMessage )
          WITH VALUE #( ( %tky       = order-%tky
                          SalesOrder = lv_so
                          SoStatus   = COND #( WHEN lv_error IS INITIAL THEN 'S' ELSE 'E' )
                          SoMessage  = COND #( WHEN lv_error IS INITIAL
                                               THEN |Sales order { lv_so } created|
                                               ELSE lv_error ) ) ).

      APPEND VALUE #( %tky = order-%tky
                      %msg = new_message_with_text(
                               severity = COND #( WHEN lv_error IS INITIAL
                                                  THEN if_abap_behv_message=>severity-success
                                                  ELSE if_abap_behv_message=>severity-error )
                               text     = COND #( WHEN lv_error IS INITIAL
                                                  THEN |Sales order { lv_so } created|
                                                  ELSE lv_error ) ) )
        TO reported-shopifyorder.
    ENDLOOP.

    READ ENTITIES OF zi_shopify_hdr_mapping IN LOCAL MODE
      ENTITY ShopifyOrder ALL FIELDS WITH CORRESPONDING #( keys )
      RESULT DATA(updated).

    result = VALUE #( FOR u IN updated ( %tky = u-%tky  %param = u ) ).
  ENDMETHOD.

ENDCLASS.

CLASS lsc_zi_shopify_hdr_mapping DEFINITION INHERITING FROM cl_abap_behavior_saver.
  PROTECTED SECTION.
    METHODS save_modified REDEFINITION.
ENDCLASS.

CLASS lsc_zi_shopify_hdr_mapping IMPLEMENTATION.

  METHOD save_modified.
    " Status set by the action -> all lines of that order message
    LOOP AT update-shopifyorder INTO DATA(upd).
      UPDATE zshopify_order
        SET sales_order = @upd-SalesOrder,
            so_status   = @upd-SoStatus,
            so_message  = @upd-SoMessage
        WHERE id           = @upd-ShopifyOrderId
          AND method       = @upd-Method
          AND updated_date = @upd-UpdatedDate
          AND updated_time = @upd-UpdatedTime.
    ENDLOOP.
  ENDMETHOD.

ENDCLASS.
