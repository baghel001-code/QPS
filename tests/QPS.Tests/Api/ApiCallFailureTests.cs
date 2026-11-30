using Application.DTOs;
using Domain.Entities.Response;
using Infrastructure.Services.V1;

namespace QPS.Tests.Api
{
    /// <summary>What the portal's API helper (APICallService.CallingAPI) returns when a call fails.</summary>
    public class ApiCallFailureTests
    {
        private const string Message = "Cannot open file \"D:\\QPS\\a.pdf\" – \"quoted\"";   // quotes and backslashes broke the old JSON

        [Fact]
        public void A_response_type_gets_the_error_code_and_message()
        {
            var r = APICallService.FailureResult<GenRes>(APICallService.ErrorJson(1004, Message));
            Assert.Equal(1004, r.responseCode);
            Assert.Equal(Message, r.responseMessage);
        }

        [Fact]
        public void ApiResult_gets_success_false_and_the_message()
        {
            var r = APICallService.FailureResult<ApiResult<int>>(APICallService.ErrorJson(1004, Message));
            Assert.False(r.Success);
            Assert.Equal(Message, r.Message);
            Assert.Equal(new[] { Message }, r.Errors);
        }

        [Fact]
        public void Lists_and_arrays_come_back_empty_instead_of_throwing()
        {
            Assert.Empty(APICallService.FailureResult<List<GenRes>>(APICallService.ErrorJson(1000, Message)));
            Assert.Empty(APICallService.FailureResult<string[]>(APICallService.ErrorJson(1000, Message)));
            Assert.Null(APICallService.FailureResult<string>(APICallService.ErrorJson(1000, Message)));
        }

        [Theory]
        [InlineData("{\"responseCode\":1,\"responseMessage\":\"ASN request 5 is not Completed.\"}", "ASN request 5 is not Completed.")]
        [InlineData("{\"title\":\"One or more validation errors occurred.\",\"status\":400}", "One or more validation errors occurred.")]
        [InlineData("<html>Bad gateway</html>", null)]
        [InlineData("", null)]
        public void The_message_of_an_error_response_is_kept(string body, string? expected)
        {
            Assert.Equal(expected, APICallService.ApiErrorMessage(body));
        }
    }
}
