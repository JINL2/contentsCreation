<?php
// PHP 업로드 제한 확인
echo "<h2>PHP Upload Limits Check</h2>";
echo "<pre>";
echo "upload_max_filesize: " . ini_get('upload_max_filesize') . "\n";
echo "post_max_size: " . ini_get('post_max_size') . "\n";
echo "memory_limit: " . ini_get('memory_limit') . "\n";
echo "max_execution_time: " . ini_get('max_execution_time') . "\n";
echo "max_input_time: " . ini_get('max_input_time') . "\n";
echo "</pre>";

// 실제 바이트로 변환
function convertToBytes($val) {
    $val = trim($val);
    $last = strtolower($val[strlen($val)-1]);
    $val = (int)$val;
    switch($last) {
        case 'g':
            $val *= 1024;
        case 'm':
            $val *= 1024;
        case 'k':
            $val *= 1024;
    }
    return $val;
}

$upload_max = convertToBytes(ini_get('upload_max_filesize'));
$post_max = convertToBytes(ini_get('post_max_size'));

echo "<h3>Actual Limits in MB:</h3>";
echo "<pre>";
echo "Max upload file size: " . round($upload_max / 1024 / 1024, 2) . " MB\n";
echo "Max POST size: " . round($post_max / 1024 / 1024, 2) . " MB\n";
echo "</pre>";

echo "<h3>Can upload 150MB file?: ";
if ($upload_max >= 150 * 1024 * 1024 && $post_max >= 150 * 1024 * 1024) {
    echo "<span style='color: green;'>YES ✓</span>";
} else {
    echo "<span style='color: red;'>NO ✗</span>";
    echo "<br>Reason: ";
    if ($upload_max < 150 * 1024 * 1024) {
        echo "upload_max_filesize is too small (" . round($upload_max / 1024 / 1024, 2) . " MB)";
    }
    if ($post_max < 150 * 1024 * 1024) {
        echo " post_max_size is too small (" . round($post_max / 1024 / 1024, 2) . " MB)";
    }
}
echo "</h3>";
?>
