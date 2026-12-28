" =====================================================================================
" ZCL_SHOPIFY_RETURN_BGOP (NEW) - background operation (bgPF) for one Shopify return.
" Started by the RAP saver of ZI_SHOPIFY_HDR_MAPPING after processOrder on a 'ReturnOrder'
" message (refund lines from Shopify stored in zshopify_order).
" Creates a customer return WITH REFERENCE to the original sales order (I_CustomerReturnTP,
" action CreateWithReference): only the refunded SO items, with the refunded quantity.
" The return number goes to sales_order, the result to so_status / so_message of all rows
" of that ReturnOrder message.
" "Uncontrolled": this class commits itself (I_CustomerReturnTP needs COMMIT ENTITIES,
" which is not allowed inside the RAP action).
" Monitor: Fiori app "Monitor Background Processes" (bgPF) if a run does not show up.
" =====================================================================================
CLASS zcl_shopify_return_bgop DEFINITION
  PUBLIC FINAL CREATE PUBLIC.

  PUBLIC SECTION.
    INTERFACES if_bgmc_op_single_tx_uncontr.

    " >>> Return reason on every return item (MSR). Fill it if your return type needs one. <<<
    CONSTANTS gc_return_reason TYPE c LENGTH 3 VALUE ''.

    TYPES:
      BEGIN OF ty_item,
        so_item  TYPE n LENGTH 6,      " item of the original sales order
        quantity TYPE decfloat34,      " refunded quantity
        unit     TYPE c LENGTH 3,      " sales unit of the SO item
      END OF ty_item,
      tt_items TYPE STANDARD TABLE OF ty_item WITH EMPTY KEY,
      BEGIN OF ty_job,
        id           TYPE zshopify_order-id,
        updated_date TYPE zshopify_order-updated_date,
        updated_time TYPE zshopify_order-updated_time,
        sales_order  TYPE zshopify_order-sales_order,   " original SO (reference)
        return_type  TYPE c LENGTH 4,                   " from zdb_ordtype_map 'Return Order'
        items        TYPE tt_items,
      END OF ty_job.

    METHODS constructor IMPORTING is_job TYPE ty_job.

    "! Start a background return. Caller must commit afterwards (RAP saver: the framework does).
    CLASS-METHODS start
      IMPORTING is_job          TYPE ty_job
      RETURNING VALUE(rv_error) TYPE string.

  PRIVATE SECTION.
    CONSTANTS gc_method TYPE zshopify_order-method VALUE 'ReturnOrder'.
    DATA ms_job TYPE ty_job.

    METHODS error_text IMPORTING reported TYPE data
                                 fallback TYPE string
                       RETURNING VALUE(r) TYPE string.
ENDCLASS.



CLASS zcl_shopify_return_bgop IMPLEMENTATION.

  METHOD constructor.
    ms_job = is_job.
  ENDMETHOD.


  METHOD start.
    TRY.
        DATA(lo_process) = cl_bgmc_process_factory=>get_default( )->create( ).
        lo_process->set_name( |Shopify return { is_job-id }| ).
        lo_process->set_operation_tx_uncontrolled( NEW zcl_shopify_return_bgop( is_job ) ).
        lo_process->save_for_execution( ).
      CATCH cx_bgmc INTO DATA(lx).
        rv_error = lx->get_text( ).
    ENDTRY.
  ENDMETHOD.


  METHOD if_bgmc_op_single_tx_uncontr~execute.
    DATA lv_status  TYPE zshopify_order-so_status.
    DATA lv_message TYPE zshopify_order-so_message.
    DATA lv_return  TYPE zshopify_order-sales_order.
    DATA lv_error   TYPE string.
    DATA lt_act     TYPE TABLE FOR ACTION IMPORT i_customerreturntp~createwithreference.

    " Original sales order with leading zeros (67 -> 0000000067)
    DATA(lv_ref) = CONV i_salesorder-salesorder( |{ condense( CONV string( ms_job-sales_order ) ) ALPHA = IN WIDTH = 10 }| ).
    DATA(lv_reason_ctl) = COND #( WHEN gc_return_reason IS NOT INITIAL
                                  THEN if_abap_behv=>mk-on ELSE if_abap_behv=>mk-off ).

    lt_act = VALUE #( ( %cid   = 'RET'
                        %param = VALUE #(
                          salesdocumenttype         = ms_job-return_type
                          referencesddocument       = lv_ref
                          _referencesddocumentitems = VALUE #( FOR i IN ms_job-items
                            ( referencesddocumentitem = i-so_item
                              requestedquantity       = i-quantity
                              requestedquantityunit   = i-unit
                              returnreason            = gc_return_reason
                              %control = VALUE #( referencesddocumentitem = if_abap_behv=>mk-on
                                                  requestedquantity       = if_abap_behv=>mk-on
                                                  requestedquantityunit   = if_abap_behv=>mk-on
                                                  returnreason            = lv_reason_ctl ) ) )
                          %control = VALUE #( salesdocumenttype   = if_abap_behv=>mk-on
                                              referencesddocument = if_abap_behv=>mk-on ) ) ) ).

    MODIFY ENTITIES OF i_customerreturntp
      ENTITY customerreturn
        EXECUTE createwithreference FROM lt_act
      MAPPED   DATA(ls_mapped)
      FAILED   DATA(ls_failed)
      REPORTED DATA(ls_reported).

    IF ls_failed IS NOT INITIAL.
      lv_error = error_text( reported = ls_reported
                             fallback = |Return for SO { ms_job-sales_order } could not be created| ).
      ROLLBACK ENTITIES.
    ELSE.
      DATA ls_temp_key TYPE STRUCTURE FOR KEY OF i_customerreturntp.
      COMMIT ENTITIES BEGIN
        RESPONSE OF i_customerreturntp
          FAILED   DATA(ls_failed_late)
          REPORTED DATA(ls_reported_late).
      IF sy-subrc = 0 AND ls_failed_late IS INITIAL.
        " Only one return per LUW: the temporary key is initial (see I_CustomerReturnTP docs)
        CONVERT KEY OF i_customerreturntp FROM ls_temp_key TO DATA(ls_final_key).
        lv_return = ls_final_key-customerreturn.
      ELSE.
        lv_error = error_text( reported = ls_reported_late
                               fallback = |Return for SO { ms_job-sales_order } could not be saved| ).
      ENDIF.
      COMMIT ENTITIES END.
    ENDIF.

    IF lv_error IS INITIAL.
      lv_status  = 'S'.
      lv_message = |Return order { lv_return } created with reference to SO { ms_job-sales_order }|.
    ELSE.
      lv_status  = 'E'.
      lv_message = |Return failed: { lv_error }|.   " cut to 255 by the type
    ENDIF.

    UPDATE zshopify_order
      SET sales_order = @lv_return,
          so_status   = @lv_status,
          so_message  = @lv_message
      WHERE id           = @ms_job-id
        AND method       = @gc_method
        AND updated_date = @ms_job-updated_date
        AND updated_time = @ms_job-updated_time.
    COMMIT WORK.
  ENDMETHOD.


  METHOD error_text.
    DATA msg TYPE REF TO if_message.
    r = fallback.
    DATA(components) = VALUE string_table( ( `CUSTOMERRETURNITEM` ) ( `CUSTOMERRETURN` ) ).
    LOOP AT components INTO DATA(comp).
      ASSIGN COMPONENT comp OF STRUCTURE reported TO FIELD-SYMBOL(<tab>).
      IF sy-subrc <> 0.
        CONTINUE.
      ENDIF.
      LOOP AT <tab> ASSIGNING FIELD-SYMBOL(<row>).
        ASSIGN COMPONENT '%MSG' OF STRUCTURE <row> TO FIELD-SYMBOL(<msg>).
        IF sy-subrc <> 0.
          CONTINUE.
        ENDIF.
        msg = <msg>.
        IF msg IS BOUND.
          r = msg->get_text( ).
          RETURN.
        ENDIF.
      ENDLOOP.
    ENDLOOP.
  ENDMETHOD.

ENDCLASS.
