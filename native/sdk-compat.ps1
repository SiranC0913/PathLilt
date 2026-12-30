#requires -Version 7.0

function Repair-SdkComparator {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Source
    )

    $prototype = 'static int _everything3_result_list_property_request_compare(const _everything3_result_list_property_request_t *a,const _everything3_result_list_property_request_t *b);'
    $adapter = 'static int pathlilt_compare(const void *a, const void *b) { return _everything3_result_list_property_request_compare(a,b); }'
    $sortCall = '_everything3_sort(result_list->sorted_property_request_array,result_list->property_request_count,_everything3_result_list_property_request_compare)'
    $sortCallPatched = '_everything3_sort(result_list->sorted_property_request_array,result_list->property_request_count,pathlilt_compare)'
    $binarySearchCall = '_everything3_binary_search(result_list->sorted_property_request_array,result_list->property_request_count,&compare_data,_everything3_result_list_property_request_compare)'
    $binarySearchCallPatched = '_everything3_binary_search(result_list->sorted_property_request_array,result_list->property_request_count,&compare_data,pathlilt_compare)'

    $prototypeCount = ([regex]::Matches($Source, [regex]::Escape($prototype))).Count
    $sortCallCount = ([regex]::Matches($Source, [regex]::Escape($sortCall))).Count
    $binarySearchCallCount = ([regex]::Matches($Source, [regex]::Escape($binarySearchCall))).Count

    if ($prototypeCount -ne 1) {
        throw "Expected exactly one comparator prototype, found $prototypeCount."
    }
    if ($sortCallCount -ne 1) {
        throw "Expected exactly one sort comparator call site, found $sortCallCount."
    }
    if ($binarySearchCallCount -ne 1) {
        throw "Expected exactly one binary-search comparator call site, found $binarySearchCallCount."
    }

    $prototypeIndex = $Source.IndexOf($prototype, [StringComparison]::Ordinal)
    $afterPrototype = $prototypeIndex + $prototype.Length
    if ($Source.Substring($afterPrototype).StartsWith("`r`n", [StringComparison]::Ordinal)) {
        $newline = "`r`n"
    }
    elseif ($Source.Substring($afterPrototype).StartsWith("`n", [StringComparison]::Ordinal)) {
        $newline = "`n"
    }
    else {
        throw 'Expected a newline immediately after the comparator prototype.'
    }

    $prototypeWithAdapter = $prototype + $newline + $adapter
    $patched = $Source.Replace($prototype, $prototypeWithAdapter)
    $patched = $patched.Replace($sortCall, $sortCallPatched)
    $patched = $patched.Replace($binarySearchCall, $binarySearchCallPatched)

    if (-not [string]::Equals($patched.Replace($prototypeWithAdapter, $prototype).Replace($sortCallPatched, $sortCall).Replace($binarySearchCallPatched, $binarySearchCall), $Source, [StringComparison]::Ordinal)) {
        throw 'Comparator repair changed unexpected source text.'
    }

    return $patched
}
