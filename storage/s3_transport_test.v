module storage

import net.s3

fn test_s3_transport_signs_conditional_headers_with_the_standard_library() ! {
	store := AwsS3Store.new('s3://polly-test/orders/production data', 'cn-north-1', AwsS3Credentials{
		access_key_id:     'test-access-key'
		secret_access_key: 'test-secret-key'
		session_token:     'test-token'
	})!
	signed := store.sign(.put, 'repos/orders/HEAD', [u8(0), 0xff], {
		'if-match': '"v1"'
	})!
	assert signed.url == 'https://s3.cn-north-1.amazonaws.com.cn/polly-test/orders/production%20data/repos/orders/HEAD'
	assert signed.headers['if-match'] == '"v1"'
	assert signed.headers['x-amz-security-token'] == 'test-token'
	assert signed.authorization.contains('SignedHeaders=host;if-match;x-amz-content-sha256;x-amz-date;x-amz-security-token')
	assert signed.headers['x-amz-content-sha256'] == s3.sha256_hex([u8(0), 0xff])

	conditional_read := store.sign(.get, 'repos/orders/HEAD', [], {
		'if-none-match': '"v1"'
	})!
	assert conditional_read.method == 'GET'
	assert conditional_read.headers['if-none-match'] == '"v1"'
	assert conditional_read.authorization.contains('SignedHeaders=host;if-none-match;')
}
