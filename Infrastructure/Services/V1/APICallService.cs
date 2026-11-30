using Application.Interfaces.V1;
using DocumentFormat.OpenXml.Wordprocessing;
using Domain.Entities.Common;
using Domain.ErrorLogger;
using MyNewEncDec;
using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text;
using System.Text.Json;
using System.Threading.Tasks;

namespace Infrastructure.Services.V1
{
    public class APICallService : IAPICall
    {
        private int _useProxy;
        public APICallService(int UseProxy)
        {
            _useProxy = UseProxy;
        }

        public async Task<RepT> CallingAPI<RepT, ReqT>(string ApiName, ReqT requestBody)
        {
            var apiResponseString = "";
            var errMsg = "No Data Found";
            // ApiDetails is null when the API list could not be loaded at startup: report "not found" instead of throwing
            var apiData = ApiName == "All" ? ApiMasterData.apiData : AllApi.ApiDetails?.FirstOrDefault(x => x.Task_Name == ApiName);  //await _GetApiOnApiName(ApiName);
            if (apiData != null)
            {
                HttpResponseMessage response = null;
                try
                {
                    var RequestObject = JsonSerializer.Serialize(requestBody);// use jsonbody instead

                    ServicePointManager.Expect100Continue = true;
                    if (!ServicePointManager.SecurityProtocol.HasFlag(SecurityProtocolType.Tls12) && !ServicePointManager.SecurityProtocol.HasFlag((SecurityProtocolType)12288))
                    {
                        ServicePointManager.SecurityProtocol = SecurityProtocolType.Tls12 | (SecurityProtocolType)12288;
                    }
                    // Set up the proxy
                    var handler = new HttpClientHandler();
                    if (_useProxy == 1)
                    {
                        var proxy = new WebProxy($"{apiData.Api_Proxy!}:{apiData.Api_Port!}", true);
                        if (!string.IsNullOrEmpty(apiData.Api_Username!) && !string.IsNullOrEmpty(apiData.Api_Pwd!))
                        {
                            proxy.Credentials = new NetworkCredential(apiData.Api_Username!, apiData.Api_Pwd!);
                        }
                        handler = new HttpClientHandler
                        {
                            Proxy = proxy,
                            UseProxy = true
                        };
                    }

                    HttpMethod httpMethod = apiData.Api_Http_Method switch
                    {
                        "GET" => HttpMethod.Get,
                        "POST" => HttpMethod.Post,
                        "PATCH" => HttpMethod.Patch,
                        "PUT" => HttpMethod.Put,
                        _ => throw new ValueNotHandledException(apiData.Api_Http_Method!)
                    };
                    // Convert to HttpClient
                    using (var httpClient = new HttpClient(handler) { Timeout = TimeSpan.FromSeconds(apiData.Api_Timeout) })
                    {
                        var httpRequestMessage = new HttpRequestMessage(httpMethod, new Uri(apiData.Api_Url!))
                        {
                            Content = new StringContent(RequestObject, Encoding.UTF8, apiData.Api_Content_Type!) // Set content if applicable

                        };

                        if (!string.IsNullOrEmpty(apiData.Api_Authorization!))
                        {
                            httpRequestMessage.Headers.Authorization = new AuthenticationHeaderValue(apiData.Api_Authorization_Type == null ? "Bearer" : apiData.Api_Authorization_Type.Trim(), apiData.Api_Authorization.Contains("Bearer") ? apiData.Api_Authorization.Trim().Remove(0, 7) : apiData.Api_Authorization.Trim());
                        }

                        ApiCallerSigning.Sign(httpRequestMessage);   // QPSApi refuses requests the portal did not sign

                        // 'For POST Method
                        if (apiData.Api_Http_Method!.ToUpper() == "POST" || apiData.Api_Http_Method!.ToUpper() == "PATCH" || apiData.Api_Http_Method!.ToUpper() == "PUT")
                        {
                            httpRequestMessage.Content.Headers.ContentLength = Encoding.UTF8.GetByteCount(RequestObject);
                        }

                        // Send the request
                        response = await httpClient.SendAsync(httpRequestMessage);
                        if (!response.IsSuccessStatusCode)
                        {
                            // keep the API's own message (e.g. 400 {"responseMessage":"..."}) instead of only "status code 400"
                            var body = await response.Content.ReadAsStringAsync();
                            throw new HttpRequestException(ApiErrorMessage(body) ?? $"The service returned {(int)response.StatusCode} {response.ReasonPhrase}.");
                        }
                        var contentType = response.Content.Headers.ContentType?.MediaType;
                        if (contentType == "application/pdf" || contentType == "application/octet-stream" || contentType == "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet")
                        {
                            var bytes = await response.Content.ReadAsByteArrayAsync();
                            var base64 = Convert.ToBase64String(bytes);
                            object? result = base64;
                            return (RepT)result!;
                        }
                        else
                        {
                            apiResponseString = await response.Content.ReadAsStringAsync();
                            return (await response!.Content!.ReadFromJsonAsync<RepT>())!;
                        }
                    }
                }
                catch (WebException ex1)
                {
                    errMsg = ex1.Message;
                    if (response != null)
                    {
                        if (apiResponseString.ToLower().Contains("<html") || apiResponseString.ToLower().Contains("<?xml"))
                        {
                            apiResponseString = ErrorJson(1001, errMsg);
                        }
                        else if (apiResponseString.Trim() == "")
                        {
                            apiResponseString = ErrorJson(1002, errMsg);
                        }
                    }
                    else
                    {
                        apiResponseString = ErrorJson(1003, errMsg);
                    }
                }
                catch (Exception ex2)
                {
                    errMsg = ex2.Message;
                    apiResponseString = ErrorJson(1004, errMsg);
                }
            }
            else
            {
                errMsg = $"API data for task '{ApiName}' not found.";
                apiResponseString = ErrorJson(1000, errMsg);
            }

            //--------------Response return
            return FailureResult<RepT>(apiResponseString);
        }

        // The error text was concatenated into JSON unescaped, so a message with a quote or backslash
        // (file paths, SQL errors) made the error itself fail to parse. Also fills ApiResult<T>'s Message/Errors.
        internal static string ErrorJson(int code, string message) => JsonSerializer.Serialize(new Dictionary<string, object>
        {
            ["responseCode"] = code,
            ["responseMessage"] = message,
            ["Success"] = false,
            ["Message"] = message,
            ["Errors"] = new[] { message },
        });

        // On failure the error JSON cannot become a List<T>, an array or a string: those callers used to get a
        // JsonException (an unhandled error on the page). They now get an empty list / array, or null.
        internal static T FailureResult<T>(string errorJson)
        {
            try
            {
                return JsonSerializer.Deserialize<T>(errorJson)!;
            }
            catch (JsonException)
            {
                var t = typeof(T);
                if (t.IsArray) return (T)(object)Array.CreateInstance(t.GetElementType()!, 0);
                if (t != typeof(string) && !t.IsAbstract && !t.IsInterface && t.GetConstructor(Type.EmptyTypes) != null)
                    return (T)Activator.CreateInstance(t)!;
                return default!;
            }
        }

        internal static string? ApiErrorMessage(string body)
        {
            try
            {
                using var doc = JsonDocument.Parse(body);
                if (doc.RootElement.ValueKind != JsonValueKind.Object) return null;
                foreach (var name in new[] { "responseMessage", "message", "Message", "title" })
                    if (doc.RootElement.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(v.GetString()))
                        return v.GetString();
            }
            catch (JsonException) { }
            return null;
        }

        public async Task<RepT> CallingSAPAPI<RepT, ReqT>(ReqT requestBody, ApiData apiData)
        {
            var apiResponseString = "";
            var errMsg = "No Data Found";
            if (apiData != null)
            {
                HttpResponseMessage response = null;
                try
                {
                    var RequestObject = JsonSerializer.Serialize(requestBody);// use jsonbody instead
                    

                    ServicePointManager.Expect100Continue = true;
                    if (!ServicePointManager.SecurityProtocol.HasFlag(SecurityProtocolType.Tls12) && !ServicePointManager.SecurityProtocol.HasFlag((SecurityProtocolType)12288))
                    {
                        ServicePointManager.SecurityProtocol = SecurityProtocolType.Tls12 | (SecurityProtocolType)12288;
                    }
                    // Set up the proxy
                    var handler = new HttpClientHandler();
                    if (_useProxy == 1)
                    {
                        var proxy = new WebProxy($"{apiData.Api_Proxy!}:{apiData.Api_Port!}", true);
                        if (!string.IsNullOrEmpty(apiData.Api_Username!) && !string.IsNullOrEmpty(apiData.Api_Pwd!))
                        {
                            proxy.Credentials = new NetworkCredential(apiData.Api_Username!, apiData.Api_Pwd!);
                        }
                        handler = new HttpClientHandler
                        {
                            Proxy = proxy,
                            UseProxy = true
                        };
                    }

                    HttpMethod httpMethod = apiData.Api_Http_Method switch
                    {
                        "GET" => HttpMethod.Get,
                        "POST" => HttpMethod.Post,
                        "PATCH" => HttpMethod.Patch,
                        "PUT" => HttpMethod.Put,
                        _ => throw new ValueNotHandledException(apiData.Api_Http_Method!)
                    };

                    using (var httpClient = new HttpClient(handler) { Timeout = TimeSpan.FromSeconds(apiData.Api_Timeout) })
                    {
                        var httpRequestMessage = new HttpRequestMessage(httpMethod, new Uri(apiData.Api_Url!))
                        {
                            Content = new StringContent(RequestObject, Encoding.UTF8, apiData.Api_Content_Type!) // Set content if applicable
                        };

                        if (!string.IsNullOrEmpty(apiData.Api_Authorization!))
                        {
                            httpRequestMessage.Headers.Authorization = new AuthenticationHeaderValue(apiData.Api_Authorization_Type == null ? "Bearer" : apiData.Api_Authorization_Type.Trim(), apiData.Api_Authorization.Contains("Bearer") ? apiData.Api_Authorization.Trim().Remove(0, 7) : apiData.Api_Authorization.Trim());
                        }

                        if (!string.IsNullOrEmpty(apiData.Api_Username!) && !string.IsNullOrEmpty(apiData.Api_Pwd!))
                        {
                            New_Enc_Dec _Enc_Dec = new New_Enc_Dec();
                            string username = apiData.Api_Username!;
                            string pwd = _Enc_Dec.My_Decode(apiData.Api_Pwd!);
                            string credentials = $"{username}:{pwd}";

                            // Encode credentials to Base64
                            string base64Credentials = Convert.ToBase64String(System.Text.Encoding.ASCII.GetBytes(credentials));

                            // Add Authorization header
                            httpRequestMessage.Headers.Add("Authorization", $"Basic {base64Credentials}");

                        }
                        if (apiData.Api_Http_Method!.ToUpper() == "POST" || apiData.Api_Http_Method!.ToUpper() == "PATCH" || apiData.Api_Http_Method!.ToUpper() == "PUT")
                        {
                            httpRequestMessage.Content.Headers.ContentLength = Encoding.UTF8.GetByteCount(RequestObject);
                        }
                        response = await httpClient.SendAsync(httpRequestMessage);
                        if (!response.IsSuccessStatusCode)
                        {
                            // keep the API's own message (e.g. 400 {"responseMessage":"..."}) instead of only "status code 400"
                            var body = await response.Content.ReadAsStringAsync();
                            throw new HttpRequestException(ApiErrorMessage(body) ?? $"The service returned {(int)response.StatusCode} {response.ReasonPhrase}.");
                        }
                        var contentType = response.Content.Headers.ContentType?.MediaType;
                        if (contentType == "application/pdf" || contentType == "application/octet-stream" || contentType == "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet")
                        {
                            var bytes = await response.Content.ReadAsByteArrayAsync();
                            var base64 = Convert.ToBase64String(bytes);
                            object? result = base64;
                            return (RepT)result!;
                        }
                        else
                        {
                            apiResponseString = await response.Content.ReadAsStringAsync();
                            return (await response!.Content!.ReadFromJsonAsync<RepT>())!;
                        }
                    }
                }
                catch (WebException ex1)
                {
                    errMsg = ex1.Message;
                    if (response != null)
                    {
                        if (apiResponseString.ToLower().Contains("<html") || apiResponseString.ToLower().Contains("<?xml"))
                        {
                            apiResponseString = ErrorJson(1001, errMsg);
                        }
                        else if (apiResponseString.Trim() == "")
                        {
                            apiResponseString = ErrorJson(1002, errMsg);
                        }
                    }
                    else
                    {
                        apiResponseString = ErrorJson(1003, errMsg);
                    }
                }
                catch (Exception ex2)
                {
                    errMsg = ex2.Message;
                    apiResponseString = ErrorJson(1004, errMsg);
                }
            }
            //--------------Response return
            return FailureResult<RepT>(apiResponseString);
        }

        public async Task<RepT> CallingGSTAPI<RepT, ReqT>(ReqT requestBody, ApiData apiData)
        {
            //return JsonSerializer.Deserialize<RepT>(GetAPIResponseString());
            var apiResponseString = "";
            var errMsg = "No Data Found";
            if (apiData != null)
            {
                //string responsestring = await GetAPIResponseString1(apiData, "", "");

                var RequestObject = JsonSerializer.Serialize(requestBody);// use jsonbody instead
                HttpResponseMessage response = null;
                try
                {
                    //ServicePointManager.Expect100Continue = true;
                    //if (!ServicePointManager.SecurityProtocol.HasFlag(SecurityProtocolType.Tls12) && !ServicePointManager.SecurityProtocol.HasFlag((SecurityProtocolType)12288))
                    //{
                    //    ServicePointManager.SecurityProtocol = SecurityProtocolType.Tls12 | (SecurityProtocolType)12288;
                    //}
                    ServicePointManager.Expect100Continue = true;
                    if (ServicePointManager.SecurityProtocol.HasFlag(SecurityProtocolType.Tls12) == false)
                    {
                        ServicePointManager.SecurityProtocol = SecurityProtocolType.Ssl3 | SecurityProtocolType.Tls12 | SecurityProtocolType.Tls11 | SecurityProtocolType.Tls;
                    }

                    // Set up the proxy
                    var handler = new HttpClientHandler();
                    if (_useProxy == 1)
                    {
                        var proxy = new WebProxy($"{apiData.Api_Proxy!}:{apiData.Api_Port!}", true);
                        if (!string.IsNullOrEmpty(apiData.Api_Username!) && !string.IsNullOrEmpty(apiData.Api_Pwd!))
                        {
                            proxy.Credentials = new NetworkCredential(apiData.Api_Username!, apiData.Api_Pwd!);
                        }
                        handler = new HttpClientHandler
                        {
                            Proxy = proxy,
                            UseProxy = true
                        };
                    }

                    HttpMethod httpMethod = apiData.Api_Http_Method switch
                    {
                        "GET" => HttpMethod.Get,
                        "POST" => HttpMethod.Post,
                        "PATCH" => HttpMethod.Patch,
                        "PUT" => HttpMethod.Put,
                        _ => throw new ValueNotHandledException(apiData.Api_Http_Method!)
                    };

                    using (var httpClient = new HttpClient(handler) { Timeout = TimeSpan.FromSeconds(apiData.Api_Timeout) })
                    {
                        var httpRequestMessage = new HttpRequestMessage(httpMethod, new Uri(apiData.Api_Url!))
                        {
                            Content = new StringContent(RequestObject, Encoding.UTF8, apiData.Api_Content_Type!) // Set content if applicable
                        };

                        if (!string.IsNullOrEmpty(apiData.Api_Authorization!))
                        {
                            if (apiData.Task_Name!.ToUpper().Contains("CLEAR_TAX"))
                            {
                                httpRequestMessage.Headers.Add("X-Cleartax-Auth-Token", apiData.Api_Authorization);
                                //if (!string.IsNullOrEmpty(AddHeader))
                                //{
                                //    httpRequestMessage.Headers.Add("gstin", AddHeader);
                                //}
                            }
                            else
                            {
                                httpRequestMessage.Headers.Authorization = new AuthenticationHeaderValue(apiData.Api_Authorization_Type == null ? "Bearer" : apiData.Api_Authorization_Type.Trim(), apiData.Api_Authorization.Contains("Bearer") ? apiData.Api_Authorization.Trim().Remove(0, 7) : apiData.Api_Authorization.Trim());
                            }

                        }

                        if (!string.IsNullOrEmpty(apiData.Api_Username!) && !string.IsNullOrEmpty(apiData.Api_Pwd!))
                        {
                            New_Enc_Dec _Enc_Dec = new New_Enc_Dec();
                            string username = apiData.Api_Username!;
                            string pwd = _Enc_Dec.My_Decode(apiData.Api_Pwd!);
                            string credentials = $"{username}:{pwd}";

                            // Encode credentials to Base64
                            string base64Credentials = Convert.ToBase64String(System.Text.Encoding.ASCII.GetBytes(credentials));

                            // Add Authorization header
                            httpRequestMessage.Headers.Add("Authorization", $"Basic {base64Credentials}");

                        }

                        if (apiData.Api_Http_Method!.ToUpper() == "POST" || apiData.Api_Http_Method!.ToUpper() == "PATCH" || apiData.Api_Http_Method!.ToUpper() == "PUT")
                        {
                            httpRequestMessage.Content.Headers.ContentLength = Encoding.UTF8.GetByteCount(RequestObject);
                        }


                        response = await httpClient.SendAsync(httpRequestMessage);
                        if (!response.IsSuccessStatusCode)
                        {
                            // keep the API's own message (e.g. 400 {"responseMessage":"..."}) instead of only "status code 400"
                            var body = await response.Content.ReadAsStringAsync();
                            throw new HttpRequestException(ApiErrorMessage(body) ?? $"The service returned {(int)response.StatusCode} {response.ReasonPhrase}.");
                        }
                        var contentType = response.Content.Headers.ContentType?.MediaType;

                        if (contentType == "application/pdf" || contentType == "application/octet-stream" || contentType == "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet")
                        {
                            var bytes = await response.Content.ReadAsByteArrayAsync();
                            var base64 = Convert.ToBase64String(bytes);
                            object? result = base64;
                            return (RepT)result!;
                        }
                        else
                        {
                            apiResponseString = await response.Content.ReadAsStringAsync();
                            return (await response!.Content!.ReadFromJsonAsync<RepT>())!;
                        }
                    }
                }
                catch (WebException ex1)
                {
                    errMsg = ex1.Message;
                    if (response != null)
                    {
                        if (apiResponseString.ToLower().Contains("<html") || apiResponseString.ToLower().Contains("<?xml"))
                        {
                            apiResponseString = ErrorJson(1001, errMsg);
                        }
                        else if (apiResponseString.Trim() == "")
                        {
                            apiResponseString = ErrorJson(1002, errMsg);
                        }
                    }
                    else
                    {
                        apiResponseString = ErrorJson(1003, errMsg);
                    }
                }
                catch (Exception ex2)
                {
                    errMsg = ex2.Message;
                    apiResponseString = ErrorJson(1004, errMsg);
                }
            }
            //--------------Response return
            return FailureResult<RepT>(apiResponseString);
        }

        private string GetAPIResponseString()
        {

            string jsonResponse = @"
                {
                  ""gstin"": ""06AAICR8494C1Z3"",
                  ""lgnm"": ""VISHAL MEGA MART LIMITED"",
                  ""stj"": ""Gurgaon (South) Ward 10"",
                  ""ctj"": ""R-29"",
                  ""rgdt"": ""24/07/2018"",
                  ""ctb"": ""Public Limited Company"",
                  ""dty"": ""Regular"",
                  ""nba"": [
                    ""Others"",
                    ""Retail Business"",
                    ""Leasing Business"",
                    ""Works Contract"",
                    ""Office / Sale Office"",
                    ""Warehouse / Depot"",
                    ""Wholesale Business"",
                    ""Recipient of Goods or Services"",
                    ""Supplier of Services"",
                    ""Import"",
                    ""Bonded Warehouse""
                  ],
                  ""sts"": ""Active"",
                  ""cxdt"": """",
                  ""tradeNam"": ""VISHAL MEGA MART LIMITED"",
                  ""stjCd"": ""HR211"",
                  ""ctjCd"": ""ZO0501"",
                  ""pradr"": {
                    ""addr"": {
                      ""bnm"": """",
                      ""st"": ""UDYOG VIHAR PHASE-1,GURGAON, HARYANA"",
                      ""loc"": ""Gurugram"",
                      ""bno"": ""PLOT NO 184, 5TH FLOOR, PLATINUM TOWER"",
                      ""stcd"": ""Haryana"",
                      ""flno"": ""5TH FLOOR"",
                      ""lt"": ""28.5079170000001"",
                      ""lg"": ""77.078244"",
                      ""dst"": ""Gurugram"",
                      ""city"": """",
                      ""pncd"": ""122016""
                    },
                    ""ntr"": ""Others, Retail Business, Leasing Business, Works Contract, Office / Sale Office, Warehouse / Depot, Wholesale Business, Recipient of Goods or Services, Supplier of Services, Import, Bonded Warehouse""
                  },
                  ""adadr"": [],
                  ""filingFreq"": ""MONTHLY"",
                  ""lastUpdated"": ""25/May/2026""
                }";
            return jsonResponse;
        }

       

    }
}
